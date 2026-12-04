// STEP → 三角网格，跑在 WKWebView 里的 OpenCASCADE（WebAssembly）。
// 协议：mayoBegin 一次算出网格，结果暂存在这页里；Swift 用 mayoChunk 分片取走（避免一次几十 MB 的桥接），
// 最后 mayoEnd 释放。所有失败都以 JSON 形式返回，不抛异常，方便定位卡在哪一步。

(function () {
  window.__mayoErr = "";
  window.addEventListener("error", function (e) {
    window.__mayoErr = String((e && e.message) || e);
  });
  var ocPromise = null;
  var stage = "boot";
  var positionsBase64 = "";
  var indicesBase64 = "";
  var edgesBase64 = "";
  var normalsBase64 = "";

  window.__progress = { stage: "idle", done: 0, total: 0 };

  // 进度用单向消息回原生：绝不在解析进行中再从原生发起 JS 调用，
  // 否则 WebKit 会把后续抛出的异常算到那条还没返回的调用上（就是之前那句桥接异常）。
  function report(stage, done, total) {
    window.__progress = { stage: stage, done: done || 0, total: total || 0 };
    try {
      if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.mayoStatus) {
        window.webkit.messageHandlers.mayoStatus.postMessage(stage + "|" + (done || 0) + "|" + (total || 0));
      }
    } catch (e) {}
  }
  function yieldTask() {
    return new Promise(function (resolve) { setTimeout(resolve, 0); });
  }

  function base64ToBytes(b64) {
    var bin = atob(b64);
    var out = new Uint8Array(bin.length);
    for (var i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
    return out;
  }

  function bytesToBase64(u8) {
    var chunk = 0x8000;
    var parts = [];
    for (var i = 0; i < u8.length; i += chunk) {
      parts.push(String.fromCharCode.apply(null, u8.subarray(i, i + chunk)));
    }
    return btoa(parts.join(""));
  }

  function boot() {
    return fetch("oc.wasm")
      .then(function (res) {
        if (!res.ok) throw new Error("内核加载失败（" + res.status + "）");
        return res.arrayBuffer();
      })
      .then(function (buf) {
        if (typeof window.OCCT !== "function") throw new Error("内核脚本没就位（window.OCCT 缺失）");
        return window.OCCT({ wasmBinary: buf, print: function () {}, printErr: function () {} });
      });
  }

  function engine() {
    if (!ocPromise) {
      ocPromise = boot().catch(function (e) {
        ocPromise = null;
        throw e;
      });
    }
    return ocPromise;
  }

  window.mayoWarmUp = function () {
    return engine().then(function () { return "ready"; }).catch(function (e) { return "fail:" + (e && e.message); });
  };

  function bboxOf(oc, shape) {
    // 不用 BRepBndLib：这个 wasm 构建在它触发 C++ 异常时缺少 ___cxa_can_catch，会直接崩掉。
    // 顶点包围盒足够用来定公差和初始取景，而且快得多。
    try {
      var lo = [Infinity, Infinity, Infinity], hi = [-Infinity, -Infinity, -Infinity];
      var ex = new oc.TopExp_Explorer_2(shape, oc.TopAbs_ShapeEnum.TopAbs_VERTEX, oc.TopAbs_ShapeEnum.TopAbs_SHAPE);
      for (; ex.More(); ex.Next()) {
        var p = oc.BRep_Tool.Pnt(oc.TopoDS.Vertex_1(ex.Current()));
        var x = p.X(), y = p.Y(), z = p.Z();
        if (x < lo[0]) lo[0] = x; if (y < lo[1]) lo[1] = y; if (z < lo[2]) lo[2] = z;
        if (x > hi[0]) hi[0] = x; if (y > hi[1]) hi[1] = y; if (z > hi[2]) hi[2] = z;
      }
      if (!isFinite(lo[0]) || !isFinite(hi[0])) return null;
      return [lo[0], hi[0], lo[1], hi[1], lo[2], hi[2]];
    } catch (e) {
      return null;
    }
  }

  function countFaces(oc, shape) {
    var explorer = new oc.TopExp_Explorer_2(
      shape,
      oc.TopAbs_ShapeEnum.TopAbs_FACE,
      oc.TopAbs_ShapeEnum.TopAbs_SHAPE
    );
    var n = 0;
    for (; explorer.More(); explorer.Next()) n++;
    return n;
  }

  /// 把一条 B-rep 边（真曲线）离散成折线：先粗采样，再按「中点偏离弦」递归细分。
  /// 这样画出来的线跟着解析曲线走，不是三角网格的顶点连线，圆孔的轮廓就是圆的。
  function edgePolyline(oc, adaptor, deflection, maxPoints) {
    var t0 = adaptor.FirstParameter();
    var t1 = adaptor.LastParameter();
    if (!(t1 > t0)) return null;

    var pts = [];
    var budget = maxPoints || 900;
    var guard = 0;

    function deviation(a, b) {
      var pa = adaptor.Value(a);
      var pb = adaptor.Value(b);
      var pm = adaptor.Value((a + b) * 0.5);
      var dx = pb.X() - pa.X(), dy = pb.Y() - pa.Y(), dz = pb.Z() - pa.Z();
      var len2 = dx * dx + dy * dy + dz * dz;
      var mx = pm.X() - pa.X(), my = pm.Y() - pa.Y(), mz = pm.Z() - pa.Z();
      if (len2 < 1e-20) return Math.sqrt(mx * mx + my * my + mz * mz) + Math.abs(pa.X() - pb.X());
      var cx = my * dz - mz * dy, cy = mz * dx - mx * dz, cz = mx * dy - my * dx;
      return Math.sqrt(cx * cx + cy * cy + cz * cz) / Math.sqrt(len2);
    }

    function emit(t) {
      var p = adaptor.Value(t);
      pts.push(p.X(), p.Y(), p.Z());
    }

    function refine(a, b, depth) {
      guard++;
      if (guard > 60000 || pts.length / 3 > budget - 2) return;
      if (depth >= 9) return;
      if (deviation(a, b) <= deflection) return;
      var m = (a + b) * 0.5;
      var pa = adaptor.Value(a), pm = adaptor.Value(m), pb = adaptor.Value(b);
      var same = Math.abs(pm.X() - pa.X()) + Math.abs(pm.Y() - pa.Y()) + Math.abs(pm.Z() - pa.Z())
               + Math.abs(pb.X() - pm.X()) + Math.abs(pb.Y() - pm.Y()) + Math.abs(pb.Z() - pm.Z());
      if (same < 1e-12) return;   // 参数退化，别再细分
      refine(a, m, depth + 1);
      refine(m, b, depth + 1);
    }

    // 粗网：24 段，之后再按偏差加密
    var coarse = 24;
    var params = [];
    for (var i = 0; i <= coarse; i++) params.push(t0 + (t1 - t0) * i / coarse);

    emit(params[0]);
    for (var k = 0; k < params.length - 1; k++) {
      refine(params[k], params[k + 1], 0);
      emit(params[k + 1]);
    }
    return pts;
  }

  function extractEdges(oc, shape, deflection, maxPoints) {
    var out = [];
    var seen = Object.create(null);
    var count = 0;
    var explorer = new oc.TopExp_Explorer_2(
      shape,
      oc.TopAbs_ShapeEnum.TopAbs_EDGE,
      oc.TopAbs_ShapeEnum.TopAbs_SHAPE
    );
    for (; explorer.More(); explorer.Next()) {
      var raw = explorer.Current();
      var edge = raw;
      try { edge = oc.TopoDS.Edge_1(raw); } catch (e) { edge = raw; }

      var adaptor = null;
      try { adaptor = new oc.BRepAdaptor_Curve_2(edge); } catch (e) { continue; }

      var t0 = 0, t1 = 0;
      try { t0 = adaptor.FirstParameter(); t1 = adaptor.LastParameter(); } catch (e) { continue; }
      if (!(t1 > t0)) continue;

      // 去重：同一条边会被相邻面重复找到
      var pa = adaptor.Value(t0), pb = adaptor.Value(t1);
      var key = [pa.X(), pa.Y(), pa.Z(), pb.X(), pb.Y(), pb.Z()].map(function (v) {
        return (Math.round(v * 1e4) / 1e4);
      }).join(",");
      if (seen[key]) continue;
      seen[key] = 1;

      var poly = edgePolyline(oc, adaptor, deflection, maxPoints);
      if (!poly || poly.length < 6) continue;
      count++;
      // 拆成独立的线段对：SceneKit 的 .line 元组按顺序两两成段，直接拼接折线会连线到别的边上
      for (var i = 0; i + 5 < poly.length; i += 3) {
        out.push(poly[i], poly[i + 1], poly[i + 2], poly[i + 3], poly[i + 4], poly[i + 5]);
      }
    }
    return { positions: out, count: count };
  }

  function collectSolids(oc, shape) {
    var list = [];
    try {
      var ex = new oc.TopExp_Explorer_2(
        shape,
        oc.TopAbs_ShapeEnum.TopAbs_SOLID,
        oc.TopAbs_ShapeEnum.TopAbs_SHAPE
      );
      for (; ex.More(); ex.Next()) {
        var current = ex.Current();
        var solid = current;
        try { solid = oc.TopoDS.Solid_1(current); } catch (e) { solid = current; }
        list.push(solid);
      }
    } catch (e) {
      list = [];
    }

    // 纯曲面/线框的 STEP 没有闭合实体，退一步按壳、再退一步按面来分块，
    // 否则这类文件会被判成「没有实体」直接失败
    if (!list.length) {
      var kinds = [oc.TopAbs_ShapeEnum.TopAbs_SHELL, oc.TopAbs_ShapeEnum.TopAbs_FACE];
      for (var k = 0; k < kinds.length && !list.length; k++) {
        try {
          var walker = new oc.TopExp_Explorer_2(shape, kinds[k], oc.TopAbs_ShapeEnum.TopAbs_SHAPE);
          for (; walker.More(); walker.Next()) {
            list.push(walker.Current());
            if (list.length > 4000) break;
          }
        } catch (e) {}
      }
    }
    return list;
  }

  /// 把若干个实体分别三角化后拼成一份大缓冲，同时记住每个实体在哪一段
  async function buildAll(oc, solids, tolerance, angular, wantEdges, edgeDeflection) {
    var positions = [], indices = [], normals = [], edges = [], parts = [];
    var faces = 0, edgeCount = 0, skipped = 0, failed = "";
    for (var s = 0; s < solids.length; s++) {
      report("mesh", s, solids.length);
      // 每个实体之间把主线程交还给 WebKit：进度能刷新，页面也不会被判成卡死
      await yieldTask();
      var r;
      try {
        r = extract(oc, solids[s], tolerance, angular);
      } catch (e) {
        // 内核抛出来就说明这个实体这一档精度吃不下（通常是内存）。
        // 再往下跑只会拿到越界访问的垃圾数据，所以立刻收手，保留已经算好的实体。
        skipped++;
        failed = (e && e.message) ? e.message : String(e);
        break;
      }
      if (!r.indices.length) continue;
      faces += r.faces;

      var vBase = positions.length / 3;
      var vStart = positions.length;
      var iStart = indices.length;
      for (var a = 0; a < r.positions.length; a++) positions.push(r.positions[a]);
      for (var b = 0; b < r.normals.length; b++) normals.push(r.normals[b]);
      for (var c = 0; c < r.indices.length; c++) indices.push(r.indices[c] + vBase);

      // 边线走解析曲线，不跟着三角网格
      var eStart = edges.length;
      if (wantEdges) {
        var line = { positions: [], count: 0 };
        try {
          line = extractEdges(oc, solids[s], edgeDeflection);
        } catch (e) {
          line = { positions: [], count: 0 };   // 边线是锦上添花，坏了也不能拖垮实体
        }
        edgeCount += line.count;
        for (var d = 0; d < line.positions.length; d++) edges.push(line.positions[d]);
      }

      parts.push({
        name: "实体 " + (parts.length + 1),
        vStart: vStart / 3,
        vCount: r.positions.length / 3,
        iStart: iStart,
        iCount: r.indices.length,
        eStart: eStart,
        eCount: edges.length - eStart
      });
    }
    return { positions: positions, indices: indices, normals: normals,
             edges: edges, parts: parts, faces: faces, edgeCount: edgeCount,
             skipped: skipped, failed: failed };
  }

  function extract(oc, shape, tolerance, angular) {
    // 关键：第 4 个参数是角度公差（原来锁死在 0.5 rad≈28.6°，曲面永远分不出细段）
    new oc.BRepMesh_IncrementalMesh_2(shape, tolerance, false, angular, true);

    var explorer = new oc.TopExp_Explorer_2(
      shape,
      oc.TopAbs_ShapeEnum.TopAbs_FACE,
      oc.TopAbs_ShapeEnum.TopAbs_SHAPE
    );
    var location = new oc.TopLoc_Location_1();

    var positions = [];
    var indices = [];
    var normals = [];
    var base = 0;
    var faces = 0;

    for (; explorer.More(); explorer.Next()) {
      var face = oc.TopoDS.Face_1(explorer.Current());
      var handle = oc.BRep_Tool.Triangulation(face, location);
      if (!handle || handle.IsNull()) continue;

      var tri = handle.get();
      var nbNodes = tri.NbNodes();
      var nbTris = tri.NbTriangles();
      if (!nbNodes || !nbTris) continue;

      faces++;
      // 曲面的反向标记：接力方向不对的话，三角面朝向会反，PBR 下就是一块亮一块暗
      var reversed = false;
      try {
        var orientation = face.Orientation_1();
        reversed = !!(orientation && orientation.value === 1);
      } catch (e) { reversed = false; }

      var tr = location.Transformation();
      for (var i = 1; i <= nbNodes; i++) {
        var p = tri.Node(i).Transformed(tr);
        positions.push(p.X(), p.Y(), p.Z());
      }
      for (var j = 1; j <= nbTris; j++) {
        var t = tri.Triangle(j);
        var i1 = base + t.Value(1) - 1, i2 = base + t.Value(2) - 1, i3 = base + t.Value(3) - 1;
        if (reversed) {
          indices.push(i1, i3, i2);
        } else {
          indices.push(i1, i2, i3);
        }
      }
      // 法线按「面内」累积：一张面自己光顺，面与面之间保持硬棱 —— 这正是 CAD 的着色方式
      var nx = new Float64Array(nbNodes);
      var ny = new Float64Array(nbNodes);
      var nz = new Float64Array(nbNodes);
      for (var t2 = 1; t2 <= nbTris; t2++) {
        var tri2 = tri.Triangle(t2);
        var a2 = tri2.Value(1), b2 = tri2.Value(2), c2 = tri2.Value(3);
        if (reversed) { var tmp = b2; b2 = c2; c2 = tmp; }
        var ax = positions[(base + a2 - 1) * 3], ay = positions[(base + a2 - 1) * 3 + 1], az = positions[(base + a2 - 1) * 3 + 2];
        var bx = positions[(base + b2 - 1) * 3], by = positions[(base + b2 - 1) * 3 + 1], bz = positions[(base + b2 - 1) * 3 + 2];
        var cx = positions[(base + c2 - 1) * 3], cy = positions[(base + c2 - 1) * 3 + 1], cz = positions[(base + c2 - 1) * 3 + 2];
        var ux = bx - ax, uy = by - ay, uz = bz - az;
        var vx = cx - ax, vy = cy - ay, vz = cz - az;
        var fx = uy * vz - uz * vy;
        var fy = uz * vx - ux * vz;
        var fz = ux * vy - uy * vx;   // 长度即面积 × 2，天然带面积权重
        if (fx * fx + fy * fy + fz * fz < 1e-20) continue;
        nx[a2 - 1] += fx; ny[a2 - 1] += fy; nz[a2 - 1] += fz;
        nx[b2 - 1] += fx; ny[b2 - 1] += fy; nz[b2 - 1] += fz;
        nx[c2 - 1] += fx; ny[c2 - 1] += fy; nz[c2 - 1] += fz;
      }
      for (var k = 0; k < nbNodes; k++) {
        var len = Math.sqrt(nx[k] * nx[k] + ny[k] * ny[k] + nz[k] * nz[k]);
        if (len < 1e-12) { normals.push(0, 0, 1); }
        else { normals.push(nx[k] / len, ny[k] / len, nz[k] / len); }
      }

      base += nbNodes;
    }

    return { positions: positions, indices: indices, normals: normals, faces: faces };
  }

  // 大装配的 STEP base64 可能有几十 MB，直接当参数塞进 callAsyncJavaScript 会撑爆桥接。
// 改成按块推送进来，再在页面内部解析，桥接每次只走 256KB。
window.mayoBuf = "";
window.mayoPush = function (chunk) {
  window.mayoBuf += String(chunk);
  return "ok";
};
window.mayoBegin = function (inputBase64, userTolerance, mode) {
  return window.mayoBeginBytes(base64ToBytes(inputBase64), userTolerance, mode);
};
// 直接让原生层把本地文件喂进来（比 base64 快得多，也不用一块块过桥）
window.mayoLoadFile = async function (path, userTolerance, mode) {
  var res = await fetch("mayo-asset://local/localfile?p=" + encodeURIComponent(String(path)));
  if (!res || !res.ok) throw new Error("无法读取文件：" + path);
  var bytes = new Uint8Array(await res.arrayBuffer());
  return window.mayoBeginBytes(bytes, userTolerance, mode);
};
window.mayoPackedParts = [];
window.mayoPushPacked = function (chunk) {
  try {
    var bin = atob(String(chunk));
    var u8 = new Uint8Array(bin.length);
    for (var i = 0; i < bin.length; i++) u8[i] = bin.charCodeAt(i);
    window.mayoPackedParts.push(u8);
    return "ok";
  } catch (e) {
    return "ERR";
  }
};
window.mayoBeginPacked = async function (userTolerance, mode) {
  var parts = window.mayoPackedParts || [];
  var size = 0;
  for (var i = 0; i < parts.length; i++) size += parts[i].length;
  var packed = new Uint8Array(size);
  var at = 0;
  for (var j = 0; j < parts.length; j++) { packed.set(parts[j], at); at += parts[j].length; }
  window.mayoPackedParts = [];
  window.mayoBuf = "";

  var bytes = null;
  var formats = ["deflate", "deflate-raw", "gzip"];
  for (var k = 0; k < formats.length && !bytes; k++) {
    try {
      var stream = new Blob([packed]).stream().pipeThrough(new DecompressionStream(formats[k]));
      bytes = new Uint8Array(await new Response(stream).arrayBuffer());
    } catch (e) { bytes = null; }
  }
  if (!bytes) throw new Error("UNZIP 无法解压传输数据");
  return window.mayoBeginBytes(bytes, userTolerance, mode);
};
window.mayoBeginBuffer = function (userTolerance, mode) {
  return window.mayoBegin(window.mayoBuf, userTolerance, mode);
};

window.mayoBeginBytes = async function (inputBytes, userTolerance, mode) {
    // mode="safe" 时不走解析边线，曲面也放宽一点，保证一定能出图
    var started = (window.performance && performance.now) ? performance.now() : Date.now();
    try {
      stage = "boot";
      report("boot");
      var oc = await engine();

      stage = "write";
      report("write");
      oc.FS.writeFile("/in.step", inputBytes);
      inputBytes = null;
      window.mayoBuf = "";                 // 立刻释放几十 MB，峰值内存降下来才不会被系统回收
      window.mayoBufBytes = null;

      stage = "read";
      report("read");
      var reader = new oc.STEPControl_Reader_1();
      var status = reader.ReadFile("/in.step");

      stage = "transfer";
      report("transfer");
      var roots = 0;
      try { roots = reader.NbRootsForTransfer(); } catch (e) { roots = 1; }
      if (!roots) {
        throw new Error("这个 STEP 里没有可导入的实体（读到 0 个根节点，status=" + status + "）");
      }
      reader.TransferRoots();

      stage = "shape";
      var shape = reader.OneShape();
      if (!shape || shape.IsNull()) throw new Error("STEP 解析结果为空（status=" + status + "）");

      stage = "bbox";
      var box = bboxOf(oc, shape);
      var diagonal = 0;
      if (box) {
        var dx = box[1] - box[0], dy = box[3] - box[2], dz = box[5] - box[4];
        diagonal = Math.sqrt(dx * dx + dy * dy + dz * dz);
      }

      // 两个精度参数一起控制：弦高 0.001mm + 角度 0.035rad（约 2°）。
      // 角度公差之前锁死在 0.5rad（28.6°），曲面被它提前截断，光调弦高根本不出效果。
      var faceCount = countFaces(oc, shape);
      var tolerance = 0.001;
      var safe = mode === "safe";
      var angular = safe ? 0.09 : 0.035;
      if (typeof userTolerance === "number" && userTolerance > 0) tolerance = userTolerance;
      if (diagonal > 0 && diagonal * 1e-6 > tolerance) tolerance = diagonal * 1e-6;

      // 精度按零件规模自动分档。
      // 这个 opencascade.js 构建关掉了 C++ 异常捕获，一旦三角化时内存不够抛出异常，整个页面就废了，
      // 所以大件必须一上来就用粗档，靠「先能打开」再谈细节。
      if (faceCount > 1200) { angular = Math.max(angular, 0.12); tolerance = Math.max(tolerance, diagonal * 0.0001); }
      if (faceCount > 2500) { angular = Math.max(angular, 0.2); tolerance = Math.max(tolerance, diagonal * 0.0004); }
      if (faceCount > 3000 || diagonal > 300) {
        angular = Math.max(angular, 0.5);
        tolerance = Math.max(tolerance, 0.5);
      }

      var wantEdges = !safe && faceCount <= 4000;
      // 边线按解析曲线离散，偏差取件尺寸的 0.2‰，最小 0.005mm
      var edgeDeflection = diagonal > 0 ? Math.max(diagonal * 0.0002, 0.005) : 0.02;

      // 装配体：一个文件里通常有多个 SOLID，逐个拆开
      var solids = collectSolids(oc, shape);
      if (!solids.length) solids = [shape];

      var result = await buildAll(oc, solids, tolerance, angular, wantEdges, edgeDeflection);
      var triangles = result.indices.length / 3;
      var retried = false;

      // 只降面数：先放角度，再放弦高
      var budget = safe ? 300000 : 460000;
      var guard = 0;
      while ((triangles > budget || (result.skipped && guard < 2)) && guard < 4) {
        if (angular < 0.16) angular *= 1.7;
        else tolerance *= 1.6;
        result = await buildAll(oc, solids, tolerance, angular, wantEdges, edgeDeflection);
        triangles = result.indices.length / 3;
        retried = true;
        guard++;
      }

      if (!result.positions.length || !triangles) {
        throw new Error("三角化结果为空（面数 " + result.faces + "，容差 " + tolerance.toFixed(3) + "）");
      }

      stage = "encode";
      report("encode", solids.length, solids.length);
      var posArray = new Float32Array(result.positions);
      var idxArray = new Uint32Array(result.indices);
      var edgeArray = new Float32Array(result.edges || []);
      var normalArray = new Float32Array(result.normals || []);
      positionsBase64 = bytesToBase64(new Uint8Array(posArray.buffer));
      indicesBase64 = bytesToBase64(new Uint8Array(idxArray.buffer));
      edgesBase64 = bytesToBase64(new Uint8Array(edgeArray.buffer));
      normalsBase64 = bytesToBase64(new Uint8Array(normalArray.buffer));

      try { reader.delete(); } catch (e) {}
      try { oc.FS.unlink("/in.step"); } catch (e) {}

      var elapsed = ((window.performance && performance.now) ? performance.now() : Date.now()) - started;
      stage = "done";

      return JSON.stringify({
        ok: true,
        vertices: posArray.length / 3,
        triangles: triangles,
        faces: result.faces,
        tolerance: tolerance,
        angular: angular,
        edgeDeflection: edgeDeflection,
        mode: safe ? "safe" : "normal",
        edgeCount: result.edgeCount || 0,
        retried: retried,
        skipped: result.skipped || 0,
        skippedReason: result.failed || "",
        diagonal: diagonal,
        milliseconds: Math.round(elapsed),
        positionsLength: positionsBase64.length,
        indicesLength: indicesBase64.length,
        edgesLength: edgesBase64.length,
        normalsLength: normalsBase64.length,
        edgeVertices: edgeArray.length / 3,
        partCount: (result.parts || []).length,
        parts: result.parts || []
      });
    } catch (e) {
      positionsBase64 = "";
      window.mayoBuf = "";
      indicesBase64 = "";
      edgesBase64 = "";
      normalsBase64 = "";
      var message = (e && e.message) ? e.message : String(e);
      window.__mayoErr = message;
      return JSON.stringify({ ok: false, stage: stage, error: message });
    }
  };

  window.mayoChunk = function (which, start, length) {
    var source = which === "e" ? edgesBase64
      : (which === "n" ? normalsBase64 : (which === "i" ? indicesBase64 : positionsBase64));
    return source.slice(start, start + length);
  };

  window.mayoEnd = function () {
    positionsBase64 = "";
    indicesBase64 = "";
    edgesBase64 = "";
    normalsBase64 = "";
    stage = "idle";
    return "ok";
  };

  // 诊断用：Swift 在失败时问一句，知道脚本/内核到底在不在
  window.mayoProgress = function () {
    return JSON.stringify(window.__progress || { stage: "idle", done: 0, total: 0 });
  };

  window.mayoDiagnose = function () {
    return JSON.stringify({
      progress: window.__progress || null,
      occt: typeof window.OCCT,
      begin: typeof window.mayoBegin,
      page: (typeof location !== "undefined") ? location.href : "",
      lastError: window.__mayoErr || "",
      errorHook: typeof window.addEventListener,
      hasWasm: typeof WebAssembly
    });
  };
})();
