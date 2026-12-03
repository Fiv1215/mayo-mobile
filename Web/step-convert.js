// STEP → 三角网格，跑在 WKWebView 里的 OpenCASCADE（WebAssembly）。
// 由 StepMesher.swift 通过 callAsyncJavaScript 调用 window.mayoConvertStep。

(function () {
  var ocPromise = null;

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
    var url = "oc.wasm";
    return fetch(url)
      .then(function (res) {
        if (!res.ok) throw new Error("内核加载失败（" + res.status + "）");
        return res.arrayBuffer();
      })
      .then(function (buf) {
        return window.OCCT({
          wasmBinary: buf,
          print: function () {},
          printErr: function () {}
        });
      });
  }

  function engine() {
    if (!ocPromise) ocPromise = boot();
    return ocPromise;
  }

  // 供 Swift 预热：App 启动后在后台把 63MB 的 wasm 编译好，用户点开 STEP 时就不用等。
  window.mayoWarmUp = function () {
    return engine().then(function () { return "ready"; });
  };

  window.mayoConvertStep = async function (inputBase64, tolerance) {
    var oc = await engine();
    var started = (window.performance && performance.now) ? performance.now() : Date.now();

    oc.FS.writeFile("/in.step", base64ToBytes(inputBase64));

    var reader = new oc.STEPControl_Reader_1();
    reader.ReadFile("/in.step");

    var roots = 0;
    try { roots = reader.NbRootsForTransfer(); } catch (e) { roots = 1; }
    if (!roots) {
      try { reader.delete(); } catch (e) {}
      throw new Error("这个 STEP 里没有可读取的三维实体");
    }
    reader.TransferRoots();

    var shape = reader.OneShape();
    if (!shape || shape.IsNull()) {
      try { reader.delete(); } catch (e) {}
      throw new Error("STEP 解析失败，实体为空");
    }

    var tol = typeof tolerance === "number" && tolerance > 0 ? tolerance : 0.3;
    new oc.BRepMesh_IncrementalMesh_2(shape, tol, false, 0.5, true);

    var explorer = new oc.TopExp_Explorer_2(
      shape,
      oc.TopAbs_ShapeEnum.TopAbs_FACE,
      oc.TopAbs_ShapeEnum.TopAbs_SHAPE
    );
    var location = new oc.TopLoc_Location_1();

    var positions = [];
    var indices = [];
    var base = 0;
    var faces = 0;

    for (; explorer.More(); explorer.Next()) {
      var face = oc.TopoDS.Face_1(explorer.Current());
      var handle = oc.BRep_Tool.Triangulation(face, location);
      if (!handle || handle.IsNull()) {
        try { face.delete(); } catch (e) {}
        continue;
      }
      var tri = handle.get();
      var nbNodes = tri.NbNodes();
      var nbTris = tri.NbTriangles();
      if (!nbNodes || !nbTris) {
        try { face.delete(); } catch (e) {}
        continue;
      }
      faces++;
      var tr = location.Transformation();
      for (var i = 1; i <= nbNodes; i++) {
        var p = tri.Node(i).Transformed(tr);
        positions.push(p.X(), p.Y(), p.Z());
      }
      for (var j = 1; j <= nbTris; j++) {
        var t = tri.Triangle(j);
        indices.push(base + t.Value(1) - 1, base + t.Value(2) - 1, base + t.Value(3) - 1);
      }
      base += nbNodes;
      try { handle.delete(); } catch (e) {}
      try { face.delete(); } catch (e) {}
    }

    try { explorer.delete(); } catch (e) {}
    try { location.delete(); } catch (e) {}
    try { shape.delete(); } catch (e) {}
    try { reader.delete(); } catch (e) {}
    try { oc.FS.unlink("/in.step"); } catch (e) {}

    var posArray = new Float32Array(positions);
    var idxArray = new Uint32Array(indices);
    var elapsed = ((window.performance && performance.now) ? performance.now() : Date.now()) - started;

    return {
      positions: bytesToBase64(new Uint8Array(posArray.buffer)),
      indices: bytesToBase64(new Uint8Array(idxArray.buffer)),
      vertices: posArray.length / 3,
      triangles: idxArray.length / 3,
      faces: faces,
      milliseconds: Math.round(elapsed)
    };
  };
})();
