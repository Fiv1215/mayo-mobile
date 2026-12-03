// STEP → 三角网格，跑在 WKWebView 里的 OpenCASCADE（WebAssembly）。
// 协议：mayoBegin 一次算出网格，结果暂存在这页里；Swift 用 mayoChunk 分片取走（避免一次几十 MB 的桥接），
// 最后 mayoEnd 释放。所有失败都以 JSON 形式返回，不抛异常，方便定位卡在哪一步。

(function () {
  var ocPromise = null;
  var stage = "boot";
  var positionsBase64 = "";
  var indicesBase64 = "";
  var edgesBase64 = "";
  var normalsBase64 = "";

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
    var box = new oc.Bnd_Box_1();
    try {
      oc.BRepBndLib.Add(shape, box, true);
      var values = [box.GetXmin(), box.GetXmax(), box.GetYmin(), box.GetYmax(), box.GetZmin(), box.GetZmax()];
      var finite = values.every(function (v) { return isFinite(v); });
      return finite ? values : null;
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
    return list;
  }

  /// 把若干个实体分别三角化后拼成一份大缓冲，同时记住每个实体在哪一段
  function buildAll(oc, solids, tolerance, wantEdges) {
    var positions = [], indices = [], normals = [], edges = [], parts = [];
    var faces = 0;
    for (var s = 0; s < solids.length; s++) {
      var r = extract(oc, solids[s], tolerance, wantEdges);
      if (!r.indices.length) continue;
      faces += r.faces;
      var vBase = positions.length / 3;
      var vStart = positions.length;
      var iStart = indices.length;
      var eStart = edges.length;
      for (var a = 0; a < r.positions.length; a++) positions.push(r.positions[a]);
      for (var b = 0; b < r.normals.length; b++) normals.push(r.normals[b]);
      for (var c = 0; c < r.indices.length; c++) indices.push(r.indices[c] + vBase);
      for (var d = 0; d < r.edges.length; d++) edges.push(r.edges[d]);
      parts.push({
        name: "实体 " + (parts.length + 1),
        vStart: vStart / 3,
        vCount: r.positions.length / 3,
        iStart: iStart,
        iCount: r.indices.length,
        eStart: eStart,
        eCount: r.edges.length
      });
    }
    return { positions: positions, indices: indices, normals: normals, edges: edges, parts: parts, faces: faces };
  }

  function extract(oc, shape, tolerance, wantEdges) {
    new oc.BRepMesh_IncrementalMesh_2(shape, tolerance, false, 0.5, true);

    var explorer = new oc.TopExp_Explorer_2(
      shape,
      oc.TopAbs_ShapeEnum.TopAbs_FACE,
      oc.TopAbs_ShapeEnum.TopAbs_SHAPE
    );
    var location = new oc.TopLoc_Location_1();

    var positions = [];
    var indices = [];
    var normals = [];
    var edgePositions = [];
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

      // 一张面内部只被一个三角面用到的边，就是这张面的边界 —— 也就是 CAD 里的棱
      if (wantEdges) {
        var usage = new Map();
        var triStart = indices.length - nbTris * 3;
        for (var e = 0; e < nbTris; e++) {
          var a = indices[triStart + e * 3] - base;
          var b = indices[triStart + e * 3 + 1] - base;
          var c = indices[triStart + e * 3 + 2] - base;
          var pairs = [[a, b], [b, c], [c, a]];
          for (var q = 0; q < 3; q++) {
            var p1 = pairs[q][0], p2 = pairs[q][1];
            var key = p1 < p2 ? p1 * nbNodes + p2 : p2 * nbNodes + p1;
            usage.set(key, (usage.get(key) || 0) + 1);
          }
        }
        usage.forEach(function (count, key) {
          if (count !== 1) return;
          var left = Math.floor(key / nbNodes);
          var right = key % nbNodes;
          var o1 = (base + left) * 3, o2 = (base + right) * 3;
          edgePositions.push(
            positions[o1], positions[o1 + 1], positions[o1 + 2],
            positions[o2], positions[o2 + 1], positions[o2 + 2]
          );
        });
      }

      base += nbNodes;
    }

    return { positions: positions, indices: indices, normals: normals, faces: faces, edges: edgePositions };
  }

  window.mayoBegin = async function (inputBase64, userTolerance) {
    var started = (window.performance && performance.now) ? performance.now() : Date.now();
    try {
      stage = "boot";
      var oc = await engine();

      stage = "write";
      oc.FS.writeFile("/in.step", base64ToBytes(inputBase64));

      stage = "read";
      var reader = new oc.STEPControl_Reader_1();
      var status = reader.ReadFile("/in.step");

      stage = "transfer";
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

      // 弦高误差 0.0033mm（0.01 再细 3 倍），只有三角面数撑不住手机内存时才逐级放宽
      var faceCount = countFaces(oc, shape);
      var tolerance = 0.0033;
      if (typeof userTolerance === "number" && userTolerance > 0) tolerance = userTolerance;
      if (diagonal > 0 && diagonal * 1e-6 > tolerance) tolerance = diagonal * 1e-6; // 极端小模型兜底

      var faceCountTotal = faceCount;
      var wantEdges = faceCountTotal <= 4000;

      // 装配体：一个文件里通常有多个 SOLID，逐个拆开，别糊成一个
      var solids = collectSolids(oc, shape);
      if (!solids.length) solids = [shape];

      var result = buildAll(oc, solids, tolerance, wantEdges);
      var triangles = result.indices.length / 3;
      var retried = false;

      var budget = 1400000;
      var guard = 0;
      while (triangles > budget && guard < 5) {
        tolerance *= 1.7;
        result = buildAll(oc, solids, tolerance, wantEdges);
        triangles = result.indices.length / 3;
        retried = true;
        guard++;
      }

      if (!result.positions.length || !triangles) {
        throw new Error("三角化结果为空（面数 " + result.faces + "，容差 " + tolerance.toFixed(3) + "）");
      }

      stage = "encode";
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
        retried: retried,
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
      indicesBase64 = "";
      edgesBase64 = "";
      normalsBase64 = "";
      var message = (e && e.message) ? e.message : String(e);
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
  window.mayoDiagnose = function () {
    return JSON.stringify({
      occt: typeof window.OCCT,
      begin: typeof window.mayoBegin,
      page: (typeof location !== "undefined") ? location.href : "",
      hasWasm: typeof WebAssembly
    });
  };
})();
