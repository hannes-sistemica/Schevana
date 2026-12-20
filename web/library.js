// The page's side of web/gpu.c and web/sdl.c, on the main thread: WebGPU
// runs gpu.c's streams (web_gpu_run), and the canvas's events go to
// sdl.c's queue. Module.web holds the device, the canvas and their state;
// shell.html makes them before Schevana starts.

addToLibrary({
  $Web__postset: 'Web.ops = Web.makeOps(); if (Module.web) { Module.web.stats = Web.stats; Module.web.held = Web.heldText; Module.web.heldBytes = Web.held; }',
  $Web: {
    // What the page reports to its server (shell.html): GPU runs and the
    // time each took on the main thread, and fences and how long their
    // work took, since the last report.
    stats: { runs: 0, runMs: 0, runMax: 0, fences: 0, fenceMs: 0, fenceMax: 0,
             slow: 0 },

    // The GPU memory the page holds, by kind, in bytes, and the largest
    // allocations; the page reports it, and logs it when the device is lost.
    held: { buffer: 0, texture: 0, staging: 0, readback: 0, uniform: 0 },
    largest: [],
    hold(kind, bytes, what) {
      Web.held[kind] += bytes;
      if (bytes > 0) {
        Web.largest.push([bytes, kind + ' ' + what]);
        Web.largest.sort((a, b) => b[0] - a[0]);
        Web.largest.length = Math.min(Web.largest.length, 8);
      }
    },
    heldText() {
      const mb = (b) => (b / 1048576).toFixed(1) + ' MB';
      return Object.entries(Web.held).map(([k, v]) => k + ' ' + mb(v)).join(', ') +
             '; largest: ' + Web.largest.map(([b, w]) => w + ' ' + mb(b)).join(', ');
    },

    objects: new Map(),
    layouts: new Map(),
    chunks: [],
    mipmapPipelines: new Map(),

    formats: { 2: 'r8unorm', 4: 'rgba8unorm', 12: 'bgra8unorm' },
    texelBytes: { r8unorm: 1, rgba8unorm: 4, bgra8unorm: 4 },
    blendFactors: [null, 'zero', 'one', 'src', 'one-minus-src', 'dst',
                   'one-minus-dst', 'src-alpha', 'one-minus-src-alpha',
                   'dst-alpha', 'one-minus-dst-alpha', 'constant',
                   'one-minus-constant', 'src-alpha-saturated'],
    blendOps: [null, 'add', 'subtract', 'reverse-subtract', 'min', 'max'],
    topologies: ['triangle-list', 'triangle-strip', 'line-list', 'line-strip',
                 'point-list'],
    loadOps: ['load', 'clear', 'clear'],
    storeOps: ['store', 'discard', 'store', 'store'],

    // A uniform push takes 256 bytes of a chunk (WebGPU's offset
    // alignment), and a binding shows a shader 1024 of them.
    UNIFORM_STRIDE: 256,
    UNIFORM_WINDOW: 1024,
    CHUNK: 65536,

    // The layout of a stage's group: uniforms at 0, read-only buffers from
    // 1, read-write ones after them, textures from 32 (schevana/shader.sls,
    // shader-wgsl).
    layout(visibility, uniforms, reads, writes, textures) {
      const key = [visibility, uniforms, reads, writes, textures].join();
      let l = Web.layouts.get(key);
      if (l) return l;
      const entries = [];
      if (uniforms) entries.push({ binding: 0, visibility,
        buffer: { type: 'uniform', hasDynamicOffset: true } });
      for (let i = 0; i < reads; i++) entries.push({ binding: 1 + i,
        visibility, buffer: { type: 'read-only-storage' } });
      for (let i = 0; i < writes; i++) entries.push({ binding: 1 + reads + i,
        visibility, buffer: { type: 'storage' } });
      for (let i = 0; i < textures; i++) entries.push({ binding: 32 + i,
        visibility, texture: { sampleType: 'unfilterable-float' } });
      l = { group: Module.web.device.createBindGroupLayout({ entries }),
            uniforms, reads, writes, textures };
      Web.layouts.set(key, l);
      return l;
    },

    string(words, at) {
      const n = words[at];
      const bytes = new Uint8Array(words.buffer, words.byteOffset + 4 * (at + 1), n);
      return new TextDecoder().decode(bytes.slice());
    },

    bytes(words, at) {
      const n = words[at];
      return new Uint8Array(words.buffer, words.byteOffset + 4 * (at + 1), n).slice();
    },

    float(words, at) {
      return new Float32Array(new Uint32Array([words[at]]).buffer)[0];
    },

    texture(id, run) {
      if (id === 1) {
        if (!run.canvasTexture) {
          run.canvasTexture = Module.web.context.getCurrentTexture();
          Module.web.frames = (Module.web.frames || 0) + 1;
          if (Module.web.firstFrame) {
            Module.web.firstFrame();
            Module.web.firstFrame = null;
          }
        }
        return run.canvasTexture;
      }
      const o = Web.objects.get(id);
      return o && o.texture;
    },

    chunk(run) {
      let c = run.chunk;
      if (!c || c.used + Web.UNIFORM_WINDOW > Web.CHUNK) {
        c = Web.chunks[run.chunks.length];
        if (!c) {
          Web.hold('uniform', Web.CHUNK, 'chunk');
          c = { buffer: Module.web.device.createBuffer({ size: Web.CHUNK,
                  usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST }),
                data: new Uint8Array(Web.CHUNK), used: 0, n: Web.chunks.length };
          Web.chunks.push(c);
        }
        c.used = 0;
        run.chunks.push(c);
        run.chunk = c;
      }
      return c;
    },

    // The bind group for a stage, from what is bound to it now; or null
    // when something the shader wants isn't bound.
    group(run, layout, stage) {
      const b = run.bound[stage];
      const key = [layout.reads, layout.writes, layout.textures,
                   b.reads.join(), b.writes.join(), b.textures.join(),
                   layout.uniforms && run.uniforms[stage] ? run.uniforms[stage].chunk.n : '']
                  .join('|');
      if (b.cache && b.cacheKey === key && b.cacheLayout === layout) return b.cache;
      const entries = [];
      const missing = (what) => {
        Web.warn('stage ' + stage + ' has no ' + what + ' bound (wants ' +
                 [layout.uniforms, layout.reads, layout.writes, layout.textures].join('/') +
                 ', has ' + [b.reads.join(','), b.writes.join(','), b.textures.join(',')].join('/') + ')');
        return null;
      };
      if (layout.uniforms) {
        const u = run.uniforms[stage];
        if (!u) return missing('uniforms');
        entries.push({ binding: 0, resource: { buffer: u.chunk.buffer,
                       size: Web.UNIFORM_WINDOW } });
      }
      for (let i = 0; i < layout.reads; i++) {
        const o = Web.objects.get(b.reads[i]);
        if (!o) return missing('read buffer ' + i);
        entries.push({ binding: 1 + i, resource: { buffer: o.buffer } });
      }
      for (let i = 0; i < layout.writes; i++) {
        const o = Web.objects.get(b.writes[i]);
        if (!o) return missing('written buffer ' + i);
        entries.push({ binding: 1 + layout.reads + i,
                       resource: { buffer: o.buffer } });
      }
      for (let i = 0; i < layout.textures; i++) {
        const t = Web.texture(b.textures[i], run);
        if (!t) return missing('texture ' + i);
        entries.push({ binding: 32 + i, resource: t.createView() });
      }
      b.cache = Module.web.device.createBindGroup({ layout: layout.group, entries });
      b.cacheKey = key;
      b.cacheLayout = layout;
      return b.cache;
    },

    setGroups(run, pass, layouts) {
      for (let g = 0; g < layouts.length; g++) {
        const [layout, stage] = layouts[g];
        const group = Web.group(run, layout, stage);
        if (!group) return false;
        pass.setBindGroup(g, group, layout.uniforms ? [run.uniforms[stage].offset] : []);
      }
      return true;
    },

    endPass(run) {
      if (run.pass) {
        run.pass.end();
        run.pass = null;
      }
    },

    mipmapPipeline(format) {
      let p = Web.mipmapPipelines.get(format);
      if (p) return p;
      const device = Module.web.device;
      const module = device.createShaderModule({ code: `
        @group(0) @binding(0) var s: sampler;
        @group(0) @binding(1) var t: texture_2d<f32>;
        struct O { @builtin(position) p: vec4<f32>, @location(0) uv: vec2<f32> };
        @vertex fn vs(@builtin(vertex_index) i: u32) -> O {
          let uv = vec2<f32>(f32((i << 1u) & 2u), f32(i & 2u));
          var o: O;
          o.p = vec4<f32>(uv * 2.0 - 1.0, 0.0, 1.0);
          o.uv = vec2<f32>(uv.x, 1.0 - uv.y);
          return o;
        }
        @fragment fn fs(o: O) -> @location(0) vec4<f32> {
          return textureSample(t, s, o.uv);
        }` });
      p = { pipeline: device.createRenderPipeline({ layout: 'auto',
              vertex: { module, entryPoint: 'vs' },
              fragment: { module, entryPoint: 'fs', targets: [{ format }] } }),
            sampler: device.createSampler({ minFilter: 'linear', magFilter: 'linear' }) };
      Web.mipmapPipelines.set(format, p);
      return p;
    },

    makeOps() {
      const GPUBU = globalThis.GPUBufferUsage, GPUTU = globalThis.GPUTextureUsage;
      const ops = [];
      ops[1] = (w, a, run) => {  // shader
        const code = Web.string(w, a + 5);
        Web.objects.set(w[a], { module: Module.web.device.createShaderModule({ code }),
          stage: w[a + 1], uniforms: w[a + 2], reads: w[a + 3], textures: w[a + 4] });
      };
      ops[2] = (w, a, run) => {  // graphics pipeline
        const vs = Web.objects.get(w[a + 1]), fs = Web.objects.get(w[a + 2]);
        const S = GPUShaderStage;
        const layouts = [Web.layout(S.VERTEX, vs.uniforms, vs.reads, 0, vs.textures),
                         Web.layout(S.FRAGMENT, fs.uniforms, fs.reads, 0, fs.textures)];
        const format = Web.formats[w[a + 4]];
        const target = { format, writeMask: w[a + 12] };
        if (w[a + 5]) target.blend = {
          color: { srcFactor: Web.blendFactors[w[a + 6]], dstFactor: Web.blendFactors[w[a + 7]],
                   operation: Web.blendOps[w[a + 8]] },
          alpha: { srcFactor: Web.blendFactors[w[a + 9]], dstFactor: Web.blendFactors[w[a + 10]],
                   operation: Web.blendOps[w[a + 11]] } };
        const device = Module.web.device;
        Web.objects.set(w[a], { layouts, pipeline: device.createRenderPipeline({
          layout: device.createPipelineLayout({ bindGroupLayouts: layouts.map(l => l.group) }),
          vertex: { module: vs.module, entryPoint: 'main0' },
          fragment: { module: fs.module, entryPoint: 'main0', targets: [target] },
          primitive: { topology: Web.topologies[w[a + 3]] } }) });
      };
      ops[3] = (w, a, run) => {  // compute pipeline
        const code = Web.string(w, a + 5);
        const device = Module.web.device;
        const layout = Web.layout(GPUShaderStage.COMPUTE, w[a + 1], w[a + 2], w[a + 3], w[a + 4]);
        Web.objects.set(w[a], { layout, pipeline: device.createComputePipeline({
          layout: device.createPipelineLayout({ bindGroupLayouts: [layout.group] }),
          compute: { module: device.createShaderModule({ code }), entryPoint: 'main0' } }) });
      };
      ops[4] = (w, a, run) => {  // buffer
        const size = Math.max(4, (w[a + 1] + 3) & ~3);
        Web.hold('buffer', size, 'buffer');
        Web.objects.set(w[a], { size, bytes: size, kind: 'buffer',
          buffer: Module.web.device.createBuffer({ size,
          usage: GPUBU.STORAGE | GPUBU.COPY_SRC | GPUBU.COPY_DST }) });
      };
      ops[5] = (w, a, run) => {  // texture
        const format = Web.formats[w[a + 1]], levels = w[a + 5];
        let usage = GPUTU.TEXTURE_BINDING | GPUTU.COPY_SRC | GPUTU.COPY_DST;
        if ((w[a + 2] & 2) || levels > 1) usage |= GPUTU.RENDER_ATTACHMENT;
        if (w[a + 2] & 48) usage |= GPUTU.STORAGE_BINDING;
        const bytes = Math.round(w[a + 3] * w[a + 4] * Web.texelBytes[format] *
                                 (levels > 1 ? 4 / 3 : 1));
        Web.hold('texture', bytes, `texture ${w[a + 3]}×${w[a + 4]} ${format} ×${levels}`);
        Web.objects.set(w[a], { format, bytes, kind: 'texture',
          texture: Module.web.device.createTexture({
            size: [w[a + 3], w[a + 4]], format, mipLevelCount: levels, usage }) });
      };
      ops[7] = (w, a, run) => {  // release
        const o = Web.objects.get(w[a]);
        Web.objects.delete(w[a]);
        if (o) run.gone.push(o);
      };
      ops[10] = (w, a, run) => {  // upload to a buffer
        const o = Web.objects.get(w[a]);
        const data = Web.bytes(w, a + 2);
        const size = (data.length + 3) & ~3;
        const at = Web.stage(run, size);
        run.staged.set(data, at);
        Web.endPass(run);
        run.encoder.copyBufferToBuffer(run.staging, at, o.buffer, w[a + 1], size);
      };
      ops[11] = (w, a, run) => {  // upload to a texture
        const o = Web.objects.get(w[a]);
        const width = w[a + 4], height = w[a + 5], row = w[a + 6];
        const texel = Web.texelBytes[o.format];
        const pitch = (width * texel + 255) & ~255;
        const data = Web.bytes(w, a + 7);
        const at = Web.stage(run, pitch * height);
        for (let y = 0; y < height; y++)
          run.staged.set(data.subarray(y * row, y * row + width * texel), at + y * pitch);
        Web.endPass(run);
        run.encoder.copyBufferToTexture({ buffer: run.staging, offset: at, bytesPerRow: pitch },
          { texture: o.texture, mipLevel: w[a + 1], origin: [w[a + 2], w[a + 3]] },
          [width, height]);
      };
      ops[12] = (w, a, run) => {  // download from a buffer
        const o = Web.objects.get(w[a]);
        const size = (w[a + 2] + 3) & ~3;
        const at = w[a + 3] + w[a + 4] * 4294967296;
        const back = Module.web.device.createBuffer({ size,
          usage: GPUBU.MAP_READ | GPUBU.COPY_DST });
        Web.hold('readback', size, 'buffer read');
        Web.endPass(run);
        run.encoder.copyBufferToBuffer(o.buffer, w[a + 1], back, 0, size);
        const n = w[a + 2];
        const pending = w[a + 5] + w[a + 6] * 4294967296;
        run.downloads.push(() => back.mapAsync(GPUMapMode.READ).then(() => {
          HEAPU8.set(new Uint8Array(back.getMappedRange(), 0, n), at);
        }).finally(() => {
          back.destroy();
          Web.held.readback -= size;
          Atomics.sub(HEAP32, pending / 4, 1);
        }));
      };
      ops[13] = (w, a, run) => {  // download from a texture
        const texture = Web.texture(w[a], run);
        const format = w[a] === 1 ? 'bgra8unorm' : Web.objects.get(w[a]).format;
        const width = w[a + 4], height = w[a + 5], row = w[a + 6];
        const texel = Web.texelBytes[format];
        const pitch = (width * texel + 255) & ~255;
        const at = w[a + 7] + w[a + 8] * 4294967296;
        const backSize = Math.max(4, pitch * height);
        const back = Module.web.device.createBuffer({ size: backSize,
          usage: GPUBU.MAP_READ | GPUBU.COPY_DST });
        Web.hold('readback', backSize, `texture read ${width}×${height}`);
        Web.endPass(run);
        run.encoder.copyTextureToBuffer(
          { texture, mipLevel: w[a + 1], origin: [w[a + 2], w[a + 3]] },
          { buffer: back, bytesPerRow: pitch }, [width, height]);
        const pending = w[a + 9] + w[a + 10] * 4294967296;
        run.downloads.push(() => back.mapAsync(GPUMapMode.READ).then(() => {
          const from = new Uint8Array(back.getMappedRange());
          for (let y = 0; y < height; y++)
            HEAPU8.set(from.subarray(y * pitch, y * pitch + width * texel), at + y * row);
        }).finally(() => {
          back.destroy();
          Web.held.readback -= backSize;
          Atomics.sub(HEAP32, pending / 4, 1);
        }));
      };
      ops[14] = (w, a, run) => {  // begin a render pass
        Web.endPass(run);
        const texture = Web.texture(w[a], run);
        if (!texture) { run.skip = true; return; }
        run.skip = false;
        run.target = [texture.width >> w[a + 1] || 1, texture.height >> w[a + 1] || 1];
        run.pass = run.encoder.beginRenderPass({ colorAttachments: [{
          view: texture.createView({ baseMipLevel: w[a + 1], mipLevelCount: 1 }),
          loadOp: Web.loadOps[w[a + 2]], storeOp: Web.storeOps[w[a + 3]],
          clearValue: [Web.float(w, a + 4), Web.float(w, a + 5),
                       Web.float(w, a + 6), Web.float(w, a + 7)] }] });
        run.pipeline = null;
      };
      ops[15] = (w, a, run) => Web.endPass(run);
      ops[16] = (w, a, run) => {  // bind a graphics pipeline
        run.pipeline = Web.objects.get(w[a]);
        if (run.pass && run.pipeline) run.pass.setPipeline(run.pipeline.pipeline);
      };
      ops[17] = (w, a, run, words) => {  // bind storage buffers
        const b = run.bound[w[a]];
        for (let i = 0; i < words - 2; i++) b.reads[w[a + 1] + i] = w[a + 2 + i];
      };
      ops[18] = (w, a, run, words) => {  // bind textures
        const b = run.bound[w[a]];
        for (let i = 0; i < words - 2; i++) b.textures[w[a + 1] + i] = w[a + 2 + i];
      };
      ops[19] = (w, a, run) => {  // push uniforms
        const c = Web.chunk(run);
        const data = Web.bytes(w, a + 2);
        c.data.set(data.subarray(0, Web.UNIFORM_WINDOW), c.used);
        run.uniforms[w[a]] = { chunk: c, offset: c.used };
        c.used += Web.UNIFORM_STRIDE * Math.ceil(Math.max(1, data.length) / Web.UNIFORM_STRIDE);
      };
      ops[20] = (w, a, run) => {  // scissor
        if (!run.pass) return;
        const [tw, th] = run.target;
        const x = Math.min(Math.max(0, w[a] | 0), tw), y = Math.min(Math.max(0, w[a + 1] | 0), th);
        run.pass.setScissorRect(x, y, Math.max(0, Math.min((w[a + 2] | 0), tw - x)),
                                Math.max(0, Math.min((w[a + 3] | 0), th - y)));
      };
      ops[21] = (w, a, run) => {  // draw
        if (!run.pass || !run.pipeline || run.skip) return;
        const p = run.pipeline;
        if (!Web.setGroups(run, run.pass, [[p.layouts[0], 0], [p.layouts[1], 1]])) {
          Web.warn('a draw with something unbound was left out');
          return;
        }
        run.pass.draw(w[a], w[a + 1], w[a + 2], w[a + 3]);
      };
      ops[22] = (w, a, run, words) => {  // begin a compute pass
        Web.endPass(run);
        run.bound[2].writes = Array.from(w.subarray(a, a + words));
        run.bound[2].cache = null;
        run.pass = run.encoder.beginComputePass();
        run.pipeline = null;
      };
      ops[23] = (w, a, run) => Web.endPass(run);
      ops[24] = (w, a, run) => {  // bind a compute pipeline
        run.pipeline = Web.objects.get(w[a]);
        if (run.pass && run.pipeline) run.pass.setPipeline(run.pipeline.pipeline);
      };
      ops[25] = (w, a, run) => {  // dispatch
        if (!run.pass || !run.pipeline) return;
        if (!Web.setGroups(run, run.pass, [[run.pipeline.layout, 2]])) {
          Web.warn('a dispatch with something unbound was left out');
          return;
        }
        run.pass.dispatchWorkgroups(w[a], w[a + 1], w[a + 2]);
      };
      ops[26] = (w, a, run) => {  // mipmaps
        const o = Web.objects.get(w[a]);
        const t = o.texture;
        Web.endPass(run);
        const m = Web.mipmapPipeline(o.format);
        for (let level = 1; level < t.mipLevelCount; level++) {
          const group = Module.web.device.createBindGroup({
            layout: m.pipeline.getBindGroupLayout(0),
            entries: [{ binding: 0, resource: m.sampler },
                      { binding: 1, resource: t.createView({ baseMipLevel: level - 1,
                                                             mipLevelCount: 1 }) }] });
          const pass = run.encoder.beginRenderPass({ colorAttachments: [{
            view: t.createView({ baseMipLevel: level, mipLevelCount: 1 }),
            loadOp: 'clear', storeOp: 'store' }] });
          pass.setPipeline(m.pipeline);
          pass.setBindGroup(0, group);
          pass.draw(3);
          pass.end();
        }
      };
      return ops;
    },

    warned: new Set(),
    warn(text) {
      if (!Web.warned.has(text)) {
        Web.warned.add(text);
        console.warn('schevana: ' + text);
      }
    },

    // What a stream's uploads take of the one staging buffer a run maps:
    // each upload's bytes, a texture's rows padded to 256, each upload
    // starting at a multiple of 256.
    stagingSize(words) {
      let at = 0, size = 0;
      while (at < words.length) {
        const head = words[at], op = head & 255, a = at + 1;
        if (op === 10) size += (words[a + 2] + 255) & ~255;
        else if (op === 11) {
          const o = Web.objects.get(words[a]);
          const texel = o ? Web.texelBytes[o.format] : 4;
          size += ((words[a + 4] * texel + 255) & ~255) * words[a + 5];
        }
        at += head >>> 8;
      }
      return size;
    },

    stage(run, size) {
      const at = run.stagedAt;
      run.stagedAt += (size + 255) & ~255;
      return at;
    },

    // A run or a fence that took long, with what the run held: shaders and
    // pipelines made, draws, uploads.
    warnSlow(what, run) {
      Web.stats.slow += 1;
      const counts = {};
      for (const op of run.trace) counts[op] = (counts[op] || 0) + 1;
      console.warn('schevana: ' + what + ' (ops ' + JSON.stringify(counts) + ')');
    },

    runStream(words, run) {
      let at = 0;
      while (at < words.length) {
        const head = words[at];
        const op = head & 255, n = head >>> 8;
        const f = Web.ops[op];
        run.trace.push(op);
        if (f) f(words, at + 1, run, n - 1);
        else Web.warn('unknown op ' + op);
        at += n;
      }
    },
  },

  web_gpu_run__deps: ['$Web'],
  web_gpu_run__proxy: 'sync',
  web_gpu_run__sig: 'vppppppp',
  web_gpu_run: (made, madeN, cmd, cmdN, gone, goneN, fence) => {
    const device = Module.web.device;
    const started = performance.now();
    const words = (p, n) => new Uint32Array(HEAPU32.buffer, p, n).slice();
    const run = { encoder: device.createCommandEncoder(), pass: null, pipeline: null,
                  staging: null, staged: null, stagedAt: 0,
                  downloads: [], gone: [], chunks: [], chunk: null,
                  uniforms: [], canvasTexture: null, skip: false, target: [0, 0],
                  bound: [0, 1, 2].map(() => ({ reads: [], writes: [], textures: [] })) };
    run.trace = [];
    try {
      const madeWords = madeN ? words(made, madeN) : null;
      const cmdWords = cmdN ? words(cmd, cmdN) : null;
      if (madeWords) Web.runStream(madeWords, run);
      const staging = cmdWords ? Web.stagingSize(cmdWords) : 0;
      if (staging) {
        run.staging = device.createBuffer({ size: staging, usage: GPUBufferUsage.COPY_SRC,
                                            mappedAtCreation: true });
        Web.hold('staging', staging, 'uploads');
        run.staged = new Uint8Array(run.staging.getMappedRange());
        run.stagedAt = 0;
      }
      if (cmdWords) Web.runStream(cmdWords, run);
      if (staging) run.staging.unmap();
      if (goneN) Web.runStream(words(gone, goneN), run);
      Web.endPass(run);
      for (const c of run.chunks) device.queue.writeBuffer(c.buffer, 0, c.data, 0, c.used);
      device.queue.submit([run.encoder.finish()]);
    } catch (e) {
      console.error('schevana: web_gpu_run', e);
    }
    if (Module.web.debug) console.log('run: ' + run.trace.join(' '));
    const took = performance.now() - started;
    Web.stats.runs += 1;
    Web.stats.runMs += took;
    Web.stats.runMax = Math.max(Web.stats.runMax, took);
    if (took > 100) Web.warnSlow('a GPU run took ' + Math.round(took) + ' ms', run);
    const loads = run.downloads.map(f => f());
    const done = device.queue.onSubmittedWorkDone();
    // the frame's work counts as busy until done (web.h, frames_busy)
    const busy = run.canvasTexture && Module.web.stateAt
      ? Module.web.stateAt / 4 + 12 : null;
    if (busy !== null) {
      Atomics.add(HEAP32, busy, 1);
      done.finally(() => {
        Atomics.sub(HEAP32, busy, 1);
        Atomics.notify(HEAP32, busy);
      });
    }
    done.then(() => {
      if (run.staging) {
        run.staging.destroy();
        Web.held.staging -= run.staging.size;
      }
      for (const o of run.gone) {
        if (o.buffer) o.buffer.destroy();
        if (o.texture) o.texture.destroy();
        if (o.kind) Web.held[o.kind] -= o.bytes;
      }
    });
    if (fence) {
      Promise.all([done, ...loads])
        .then(() => {
          const waited = performance.now() - started;
          Web.stats.fences += 1;
          Web.stats.fenceMs += waited;
          Web.stats.fenceMax = Math.max(Web.stats.fenceMax, waited);
          if (waited > 500) Web.warnSlow('a fence took ' + Math.round(waited) + ' ms', run);
        }).catch(e => console.error('schevana: fence', e))
        .finally(() => {
          Atomics.store(HEAP32, fence / 4, 1);
          Atomics.notify(HEAP32, fence / 4);
        });
    }
  },

  $WebHttp: { next: 1, responses: new Map() },

  // A response's bytes, as they come, for web/http.c: each one counts up
  // tick, on which a reader waits.
  web_http_start__deps: ['$WebHttp'],
  web_http_start__proxy: 'sync',
  web_http_start__sig: 'ipppppp',
  web_http_start: (method, url, headers, body, n, tick) => {
    const handle = WebHttp.next++;
    const r = { chunks: [], done: false, failed: false, status: 0 };
    WebHttp.responses.set(handle, r);
    const told = () => {
      Atomics.add(HEAP32, tick / 4, 1);
      Atomics.notify(HEAP32, tick / 4);
    };
    const names = {};
    for (const line of UTF8ToString(headers).split('\n')) {
      const at = line.indexOf(':');
      if (at > 0) names[line.slice(0, at).trim()] = line.slice(at + 1).trim();
    }
    fetch(UTF8ToString(url), { method: UTF8ToString(method), headers: names,
                               body: n ? HEAPU8.slice(body, body + n) : undefined })
      .then(async (response) => {
        r.status = response.status;
        const reader = response.body.getReader();
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          r.chunks.push(value);
          told();
        }
      })
      .catch((e) => {
        r.failed = true;
        console.warn('schevana: fetch', e);
      })
      .finally(() => {
        r.done = true;
        told();
      });
    return handle;
  },

  // Puts the response's next bytes in buffer: how many, 0 at its end, -1
  // where it failed, -2 while it has none yet.
  web_http_take__deps: ['$WebHttp'],
  web_http_take__proxy: 'sync',
  web_http_take__sig: 'iipi',
  web_http_take: (handle, buffer, capacity) => {
    const r = WebHttp.responses.get(handle);
    if (!r) return -1;
    if (r.chunks.length) {
      const c = r.chunks[0];
      const n = Math.min(capacity, c.length);
      HEAPU8.set(c.subarray(0, n), buffer);
      if (n < c.length) r.chunks[0] = c.subarray(n);
      else r.chunks.shift();
      return n;
    }
    if (r.done) return r.failed ? -1 : 0;
    return -2;
  },

  web_http_status__deps: ['$WebHttp'],
  web_http_status__proxy: 'sync',
  web_http_status__sig: 'ii',
  web_http_status: (handle) => {
    const r = WebHttp.responses.get(handle);
    return r ? r.status : 0;
  },

  web_http_close__deps: ['$WebHttp'],
  web_http_close__proxy: 'sync',
  web_http_close__sig: 'vi',
  web_http_close: (handle) => { WebHttp.responses.delete(handle); },

  web_set_title__proxy: 'sync',
  web_set_title__sig: 'vp',
  web_set_title: (title) => { document.title = UTF8ToString(title); },

  web_set_cursor__proxy: 'sync',
  web_set_cursor__sig: 'vi',
  web_set_cursor: (shape) => {
    const names = ['default', 'text', 'wait', 'crosshair', 'progress', 'nwse-resize',
                   'nesw-resize', 'ew-resize', 'ns-resize', 'move', 'not-allowed',
                   'pointer', 'nw-resize', 'n-resize', 'ne-resize', 'e-resize',
                   'se-resize', 's-resize', 'sw-resize', 'w-resize'];
    Module.web.canvas.style.cursor = names[shape] || 'default';
  },

  web_set_clipboard__proxy: 'sync',
  web_set_clipboard__sig: 'vp',
  web_set_clipboard: (text) => {
    const s = UTF8ToString(text);
    if (navigator.clipboard) navigator.clipboard.writeText(s).catch(() => {});
  },

  web_set_fullscreen__proxy: 'sync',
  web_set_fullscreen__sig: 'vi',
  web_set_fullscreen: (on) => {
    if (on && !document.fullscreenElement)
      document.documentElement.requestFullscreen().catch(() => {});
    else if (!on && document.fullscreenElement)
      document.exitFullscreen().catch(() => {});
  },
});
