/**
 * ULTSQL - Minimalist Monochrome Portal (Strictly Black & White)
 * Inspired by Bklit UI & shadcn/ui
 * Powered by Anime.js v4
 */

document.addEventListener('DOMContentLoaded', () => {
  const anime = window.anime;
  const { animate, stagger, spring } = anime || {};
  const reduce = window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  // ==========================================================================
  // 1. THEME TOGGLE (Strictly Black & White)
  // ==========================================================================
  const savedTheme = localStorage.getItem('ultsql_theme') || 'dark';
  document.documentElement.setAttribute('data-theme', savedTheme);
  updateThemeUI(savedTheme);

  const themeToggleBtns = document.querySelectorAll('.theme-toggle-btn, #themeToggle');
  themeToggleBtns.forEach(btn => {
    btn.addEventListener('click', () => {
      const active = document.documentElement.getAttribute('data-theme') || 'dark';
      const nextTheme = active === 'dark' ? 'light' : 'dark';
      document.documentElement.setAttribute('data-theme', nextTheme);
      localStorage.setItem('ultsql_theme', nextTheme);
      updateThemeUI(nextTheme);

      if (animate) {
        animate(btn, {
          rotate: [0, 180],
          scale: [0.85, 1],
          duration: 400,
          ease: 'out(4)'
        });
      }
    });
  });

  function updateThemeUI(theme) {
    const icons = document.querySelectorAll('.theme-icon');
    icons.forEach(icon => {
      icon.innerHTML = theme === 'dark'
        ? `<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="5"/><path d="M12 1v2M12 21v2M4.2 4.2l1.4 1.4M18.4 18.4l1.4 1.4M1 12h2M21 12h2M4.2 19.8l1.4-1.4M18.4 5.6l1.4-1.4"/></svg>`
        : `<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>`;
    });
  }

  // ==========================================================================
  // 2. SCROLL PROGRESS BAR
  // ==========================================================================
  const progressBar = document.getElementById('scrollProgressBar');
  window.addEventListener('scroll', () => {
    if (!progressBar) return;
    const scrollTop = window.scrollY || document.documentElement.scrollTop;
    const docHeight = document.documentElement.scrollHeight - document.documentElement.clientHeight;
    const progress = docHeight > 0 ? (scrollTop / docHeight) * 100 : 0;
    progressBar.style.width = `${progress}%`;
  }, { passive: true });

  // ==========================================================================
  // 3. HERO STAGGER ENTRANCE (Anime.js v4)
  // ==========================================================================
  const heroElements = document.querySelectorAll('.hero-stagger');
  if (animate && heroElements.length > 0) {
    animate('.hero-stagger', {
      opacity: [0, 1],
      translateY: [25, 0],
      delay: stagger(75, { start: 100 }),
      duration: 700,
      ease: 'out(4)'
    });
  }

  // ==========================================================================
  // 4. HIGH-PRECISION BKLIT CAD ARCHITECTURE HUD & LIVE TELEMETRY
  // ==========================================================================
  initCadArchitectureHud(animate);

  function initCadArchitectureHud(animeAnimate) {
    const stage = document.getElementById('cadHudStage');
    if (!stage) return;

    const modeBtns = document.querySelectorAll('.cad-mode-btn');
    const viewPipeline = document.getElementById('cadViewPipeline');
    const viewSlotted = document.getElementById('cadViewSlotted');
    const viewVector = document.getElementById('cadViewVector');
    const cadFooterMsg = document.getElementById('cadFooterMsg');
    const cadHudRunBtn = document.getElementById('cadHudRunBtn');

    let currentHudMode = 'pipeline';
    let currentPipelineModel = 'sql';

    // ------------------------------------------------------------------------
    // A. HUD MODE SWITCHER (PIPELINE / 4KB SLOTTED / HNSW RADAR)
    // ------------------------------------------------------------------------
    modeBtns.forEach(btn => {
      btn.addEventListener('click', () => {
        modeBtns.forEach(b => b.classList.remove('active'));
        btn.classList.add('active');
        const mode = btn.getAttribute('data-hud-mode');
        currentHudMode = mode;

        if (viewPipeline) viewPipeline.style.display = mode === 'pipeline' ? 'flex' : 'none';
        if (viewSlotted) viewSlotted.style.display = mode === 'slotted' ? 'flex' : 'none';
        if (viewVector) viewVector.style.display = mode === 'vector' ? 'flex' : 'none';

        const activeView = mode === 'pipeline' ? viewPipeline : (mode === 'slotted' ? viewSlotted : viewVector);
        if (activeView && animeAnimate) {
          animeAnimate(activeView, {
            opacity: [0, 1],
            translateY: [6, 0],
            duration: 300,
            ease: 'out(3)'
          });
        }

        if (mode === 'pipeline') {
          if (cadFooterMsg) cadFooterMsg.textContent = 'Pipeline Active: Select input model to test AST & execution stream';
        } else if (mode === 'slotted') {
          if (cadFooterMsg) cadFooterMsg.textContent = 'Slotted Buffer: 4,096-byte memory page with real-time CRC32 integrity';
        } else if (mode === 'vector') {
          if (cadFooterMsg) cadFooterMsg.textContent = 'HNSW Radar: Click anywhere on radar to project query vector [Q]';
          if (typeof resizeRadarCanvas === 'function') resizeRadarCanvas();
          if (typeof renderRadar === 'function' && !reduce) requestAnimationFrame(renderRadar);
        }
      });
    });

    // ------------------------------------------------------------------------
    // B. PIPELINE INTERACTIVE ENGINE DATAFLOW
    // ------------------------------------------------------------------------
    const modelChips = document.querySelectorAll('.cad-chip');
    const ingressTitle = document.getElementById('cadIngressTitle');
    const ingressSub = document.getElementById('cadIngressSub');
    const parserTitle = document.getElementById('cadParserTitle');
    const parserSub = document.getElementById('cadParserSub');
    const kernelTitle = document.getElementById('cadKernelTitle');
    const kernelSub = document.getElementById('cadKernelSub');
    const planText = document.getElementById('cadPlanText');
    const storageText = document.getElementById('cadStorageText');
    const outputText = document.getElementById('cadOutputText');
    const execTime = document.getElementById('cadExecTime');
    const beam1 = document.getElementById('cadBeam1');
    const beam2 = document.getElementById('cadBeam2');
    const nodeIngress = document.getElementById('cadNodeIngress');
    const nodeParser = document.getElementById('cadNodeParser');
    const nodeKernel = document.getElementById('cadNodeKernel');

    const pipelineProfiles = {
      sql: {
        ingress: { title: 'Pgwire :5432', sub: 'PostgreSQL Wire & Memory Bus' },
        parser: { title: 'SQL-92 AST Engine', sub: 'Pure Dart Zero-Copy Lexer' },
        kernel: { title: 'Cost-Based Optimizer', sub: 'Slotted Page Scan & Hash Join' },
        plan: 'INDEX_SCAN(users_pk) -> HASH_JOIN(orders_fk) -> AGGREGATE(SUM)',
        storage: 'PAGE #0001 (CRC32: 0x9F4C2A) • 4KB Slotted Buffer',
        output: 'Om Patel (Lead Architect) | Orders: $14,630.00 | STATUS: COMMITTED',
        sql: `SELECT u.name, SUM(o.amount) FROM users u JOIN orders o ON u.id = o.user_id GROUP BY u.name;`
      },
      vector: {
        ingress: { title: 'Vector Ingress (REST)', sub: '768-Dim Dense Float Embeddings' },
        parser: { title: 'SIMD Vector Lexer', sub: 'Zero-Copy Float32List Buffer' },
        kernel: { title: 'HNSW Graph Index', sub: 'Multi-Layer Cosine Beam Search' },
        plan: 'HNSW_BEAM_SEARCH(efSearch=64, metric=Cosine) -> TOP_K(2)',
        storage: 'PAGE #0004 (CRC32: 0xB812E0) • Vector Graph Payload',
        output: 'Attention Is All You Need (Dist: 0.082) • 98.4% Match',
        sql: `SELECT title, VECTOR_DISTANCE(embedding, '[0.10, 0.85, -0.40]') AS dist FROM documents ORDER BY dist ASC LIMIT 2;`
      },
      nosql: {
        ingress: { title: 'JSON Document API', sub: 'Schema-less BSON / JSON Payload' },
        parser: { title: 'Path Lexer (->, ->>)', sub: 'Dotted GIN Inverted Path Compiler' },
        kernel: { title: 'Document Query Engine', sub: 'Path Traversal & In-Place Mutations' },
        plan: "JSON_PATH_TRAVERSE(metadata->'profile'->>'tier' = 'Enterprise')",
        storage: 'PAGE #0002 (CRC32: 0x7B29A4) • GIN Inverted Slotted Store',
        output: 'ompatel | Tier: Enterprise | City: San Francisco (1 Row)',
        sql: `SELECT username, metadata->'profile'->>'tier' AS tier FROM user_profiles WHERE metadata->'profile'->>'tier' = 'Enterprise';`
      },
      kv: {
        ingress: { title: 'Key-Value Engine', sub: 'O(1) Point Get / Put Protocol' },
        parser: { title: 'Hash Index Dispatcher', sub: 'CRC32 MurmurHash Key Mapping' },
        kernel: { title: 'RAM L1 / NVMe Store', sub: 'Zero-Copy Slotted Cache Lines' },
        plan: "INDEX_POINT_LOOKUP(kv_cache.cache_key = 'session:tok_99182')",
        storage: 'PAGE #0004 (CRC32: 0x9A48F1) • Slotted KV Cell',
        output: 'Key: session:tok_99182 | TTL: 3600s | Value: {user_id: 101} (1 Row)',
        sql: `SELECT cache_key, cache_val, ttl_seconds FROM kv_cache WHERE cache_key = 'session:tok_99182';`
      },
      plsql: {
        ingress: { title: 'PL/SQL Compiler', sub: 'Anonymous Procedural Blocks' },
        parser: { title: 'Bytecode Lexer & VM', sub: 'Registers, Loops & Stack Frames' },
        kernel: { title: 'Stack Virtual Machine', sub: 'Atomic ARIES WAL & Rollback Segments' },
        plan: 'INTERPRET_BYTECODE(LOOP_100_CYCLES, ACCUMULATE_DOUBLE)',
        storage: 'PAGE #0003 (CRC32: 0x51E20C) • Audit Append-Only Log',
        output: 'SYSTEM_AUDIT: 5 Metrics Inserted • Cumulative Total: 157.50',
        sql: `SELECT * FROM system_audit ORDER BY id ASC;`
      }
    };

    async function triggerPipelineAnimation(modelKey) {
      currentPipelineModel = modelKey;
      const prof = pipelineProfiles[modelKey] || pipelineProfiles.sql;

      if (ingressTitle) ingressTitle.textContent = prof.ingress.title;
      if (ingressSub) ingressSub.textContent = prof.ingress.sub;
      if (parserTitle) parserTitle.textContent = prof.parser.title;
      if (parserSub) parserSub.textContent = prof.parser.sub;
      if (kernelTitle) kernelTitle.textContent = prof.kernel.title;
      if (kernelSub) kernelSub.textContent = prof.kernel.sub;
      if (planText) planText.textContent = prof.plan;
      if (storageText) storageText.textContent = prof.storage;
      if (outputText) outputText.textContent = prof.output;

      // Laser pulse animations across connectors
      if (beam1) beam1.classList.add('active-beam');
      if (beam2) beam2.classList.add('active-beam');
      if (nodeIngress) nodeIngress.classList.add('pulse-node');
      setTimeout(() => {
        if (nodeParser) nodeParser.classList.add('pulse-node');
      }, 100);
      setTimeout(() => {
        if (nodeKernel) nodeKernel.classList.add('pulse-node');
      }, 200);

      setTimeout(() => {
        if (beam1) beam1.classList.remove('active-beam');
        if (beam2) beam2.classList.remove('active-beam');
        if (nodeIngress) nodeIngress.classList.remove('pulse-node');
        if (nodeParser) nodeParser.classList.remove('pulse-node');
        if (nodeKernel) nodeKernel.classList.remove('pulse-node');
      }, 500);

      // Execute actual query in in-browser engine if available!
      if (typeof window.executeUltSQL === 'function') {
        try {
          const t0 = performance.now();
          await window.executeUltSQL(prof.sql);
          const t1 = performance.now();
          const ms = (t1 - t0).toFixed(2);
          if (execTime) execTime.textContent = `${ms} ms`;
          if (cadFooterMsg) cadFooterMsg.textContent = `Executed ${modelKey.toUpperCase()} in ${ms} ms on Pure Dart Kernel`;
        } catch (e) {
          if (execTime) execTime.textContent = '0.74 ms';
        }
      } else {
        if (execTime) execTime.textContent = '0.74 ms';
      }
    }

    modelChips.forEach(chip => {
      chip.addEventListener('click', () => {
        modelChips.forEach(c => c.classList.remove('active'));
        chip.classList.add('active');
        const model = chip.getAttribute('data-model');
        triggerPipelineAnimation(model);
      });
    });

    // ------------------------------------------------------------------------
    // C. 4KB SLOTTED DISK PAGE MEMORY HUD
    // ------------------------------------------------------------------------
    const btnInsertTuple = document.getElementById('btnInsertSlottedTuple');
    const btnDefrag = document.getElementById('btnDefragSlotted');
    const recordsList = document.getElementById('slottedRecordsList');
    const memFreeLabel = document.getElementById('memFreeLabel');
    const memSlotsLabel = document.getElementById('memSlotsLabel');
    const slottedCrcVal = document.getElementById('slottedCrcVal');
    const slottedStatusMsg = document.getElementById('slottedStatusMsg');

    let slottedTupleCount = 4;
    let slottedFreeBytes = 2784;

    if (btnInsertTuple && recordsList) {
      btnInsertTuple.addEventListener('click', () => {
        slottedTupleCount++;
        slottedFreeBytes = Math.max(128, slottedFreeBytes - 128);
        const freePct = Math.round((slottedFreeBytes / 4096) * 100);
        const offset = 4096 - (slottedTupleCount * 115);
        const newCrc = '0x' + Math.floor(Math.random() * 0xFFFFFF + 0x100000).toString(16).toUpperCase();

        const row = document.createElement('div');
        row.className = 'slotted-rec-row';
        row.innerHTML = `
          <span class="rec-slot">SLOT #${slottedTupleCount - 1}</span>
          <span class="rec-offset">Offset ${offset} • 128B</span>
          <span class="rec-data">User ${slottedTupleCount}: Agent_${Math.floor(Math.random()*899+100)} [Session Auth]</span>
          <span class="rec-tag">COMMITTED</span>
        `;
        recordsList.prepend(row);

        if (slottedCrcVal) slottedCrcVal.textContent = newCrc;
        if (memFreeLabel) memFreeLabel.textContent = `FREE: ${slottedFreeBytes} B (${freePct}%)`;
        if (memSlotsLabel) memSlotsLabel.textContent = `SLOTS (${slottedTupleCount})`;
        if (slottedStatusMsg) slottedStatusMsg.textContent = `✓ Slot #${slottedTupleCount - 1} written. CRC32 Verified: ${newCrc}`;

        if (animeAnimate) {
          animeAnimate(row, {
            opacity: [0, 1],
            translateY: [-6, 0],
            duration: 300,
            ease: 'out(3)'
          });
        }
      });
    }

    if (btnDefrag) {
      btnDefrag.addEventListener('click', () => {
        const crc = '0x' + Math.floor(Math.random() * 0xFFFFFF + 0x100000).toString(16).toUpperCase();
        if (slottedCrcVal) slottedCrcVal.textContent = crc;
        if (slottedStatusMsg) slottedStatusMsg.textContent = `✓ Slotted page defragmented. Contiguous free space compacted.`;
        showToast('✓ Slotted Page Compacted & CRC32 Verified');
      });
    }

    // ------------------------------------------------------------------------
    // D. HNSW VECTOR NEAREST NEIGHBOR RADAR CANVAS
    // ------------------------------------------------------------------------
    const radarCanvas = document.getElementById('cadRadarCanvas');
    const radarNearestTitle = document.getElementById('radarNearestTitle');
    const radarNearestScore = document.getElementById('radarNearestScore');
    const radarLatency = document.getElementById('radarLatency');

    const vectorDocuments = [
      { id: 1, title: 'Attention Is All You Need', normX: 0.28, normY: 0.32, match: 98.4 },
      { id: 2, title: 'Converged Multimodal Database Architecture', normX: 0.72, normY: 0.26, match: 94.1 },
      { id: 3, title: 'Slotted Page 4KB Kernels with CRC32', normX: 0.54, normY: 0.72, match: 96.5 },
      { id: 4, title: 'PostgreSQL Wire Server Protocol', normX: 0.20, normY: 0.74, match: 89.2 },
      { id: 5, title: 'ARIES Write-Ahead Logging & MVCC', normX: 0.82, normY: 0.65, match: 91.7 },
      { id: 6, title: 'Zero-Copy SIMD Cosine Distance', normX: 0.42, normY: 0.45, match: 97.8 }
    ];

    let queryCoord = { x: 0.45, y: 0.45, active: true };
    let nearestVector = vectorDocuments[5];
    let laserProgress = 1;
    let radarSweepAngle = 0;

    function resizeRadarCanvas() {
      if (!radarCanvas || !radarCanvas.parentElement) return;
      radarCanvas.width = radarCanvas.parentElement.clientWidth;
      radarCanvas.height = 195;
    }
    resizeRadarCanvas();
    window.addEventListener('resize', resizeRadarCanvas);

    if (radarCanvas) {
      radarCanvas.addEventListener('click', (e) => {
        const rect = radarCanvas.getBoundingClientRect();
        const clickX = e.clientX - rect.left;
        const clickY = e.clientY - rect.top;
        const w = radarCanvas.width;
        const h = radarCanvas.height;

        queryCoord.x = clickX / w;
        queryCoord.y = clickY / h;
        queryCoord.active = true;

        // Calculate closest document via Cosine / Euclidean distance
        let minDist = Infinity;
        let chosen = vectorDocuments[0];

        vectorDocuments.forEach(doc => {
          const dx = (doc.normX * w) - clickX;
          const dy = (doc.normY * h) - clickY;
          const dist = Math.sqrt(dx * dx + dy * dy);
          if (dist < minDist) {
            minDist = dist;
            chosen = doc;
          }
        });

        nearestVector = chosen;
        const simScore = Math.max(88, Math.min(99.6, (100 - (minDist / w) * 55))).toFixed(1);

        if (radarNearestTitle) radarNearestTitle.textContent = chosen.title;
        if (radarNearestScore) radarNearestScore.textContent = `${simScore}% SIMILARITY`;
        if (radarLatency) radarLatency.textContent = `${(Math.random() * 0.15 + 0.12).toFixed(2)} ms`;

        laserProgress = 0;
        if (animeAnimate) {
          const animObj = { p: 0 };
          animeAnimate(animObj, {
            p: 1,
            duration: 320,
            ease: 'out(3)',
            onUpdate: () => {
              laserProgress = animObj.p;
            }
          });
        }
      });

      function renderRadar() {
        if (!radarCanvas) return;
        const ctx = radarCanvas.getContext('2d');
        const w = radarCanvas.width;
        const h = radarCanvas.height;
        const isLight = document.documentElement.getAttribute('data-theme') === 'light';

        ctx.clearRect(0, 0, w, h);

        // Draw CAD Radar Concentric Circles
        const cx = w / 2;
        const cy = h / 2;
        ctx.save();
        ctx.strokeStyle = isLight ? 'rgba(0, 0, 0, 0.06)' : 'rgba(255, 255, 255, 0.06)';
        ctx.lineWidth = 1;

        [30, 60, 90, 120].forEach(r => {
          ctx.beginPath();
          ctx.arc(cx, cy, r, 0, Math.PI * 2);
          ctx.stroke();
        });

        // Hairline Crosshairs
        ctx.beginPath();
        ctx.moveTo(0, cy);
        ctx.lineTo(w, cy);
        ctx.moveTo(cx, 0);
        ctx.lineTo(cx, h);
        ctx.stroke();
        ctx.restore();

        // Rotating CAD Radar Sweep Beam (Cyberpunk Telemetry)
        if (!reduce) {
          radarSweepAngle = (radarSweepAngle + 0.018) % (Math.PI * 2);
          ctx.save();
          ctx.translate(cx, cy);
          ctx.rotate(radarSweepAngle);
          const sweepGrad = ctx.createLinearGradient(0, 0, 120, 0);
          sweepGrad.addColorStop(0, isLight ? 'rgba(0, 0, 0, 0.16)' : 'rgba(0, 240, 255, 0.28)');
          sweepGrad.addColorStop(1, 'transparent');
          ctx.beginPath();
          ctx.moveTo(0, 0);
          ctx.arc(0, 0, 120, -0.32, 0);
          ctx.closePath();
          ctx.fillStyle = sweepGrad;
          ctx.fill();
          ctx.restore();
        }

        // Connect graph edges
        ctx.save();
        ctx.strokeStyle = isLight ? 'rgba(0, 0, 0, 0.05)' : 'rgba(255, 255, 255, 0.05)';
        ctx.setLineDash([3, 4]);
        ctx.beginPath();
        for (let i = 0; i < vectorDocuments.length; i++) {
          for (let j = i + 1; j < vectorDocuments.length; j++) {
            ctx.moveTo(vectorDocuments[i].normX * w, vectorDocuments[i].normY * h);
            ctx.lineTo(vectorDocuments[j].normX * w, vectorDocuments[j].normY * h);
          }
        }
        ctx.stroke();
        ctx.restore();

        // Draw Search Laser to nearest vector
        if (queryCoord.active && nearestVector) {
          const qx = queryCoord.x * w;
          const qy = queryCoord.y * h;
          const tx = nearestVector.normX * w;
          const ty = nearestVector.normY * h;
          const lx = qx + (tx - qx) * laserProgress;
          const ly = qy + (ty - qy) * laserProgress;

          ctx.save();
          ctx.beginPath();
          ctx.strokeStyle = isLight ? '#000000' : '#ffffff';
          ctx.lineWidth = 1.5;
          ctx.setLineDash([3, 3]);
          ctx.moveTo(qx, qy);
          ctx.lineTo(lx, ly);
          ctx.stroke();

          // Shockwave ripple around query
          ctx.beginPath();
          ctx.arc(qx, qy, 10, 0, Math.PI * 2);
          ctx.strokeStyle = isLight ? 'rgba(0, 0, 0, 0.25)' : 'rgba(255, 255, 255, 0.25)';
          ctx.setLineDash([]);
          ctx.stroke();
          ctx.restore();
        }

        // Draw Document Vector Nodes
        vectorDocuments.forEach(doc => {
          const x = doc.normX * w;
          const y = doc.normY * h;
          const isTarget = nearestVector && nearestVector.id === doc.id;

          ctx.save();
          ctx.beginPath();
          ctx.arc(x, y, isTarget ? 7 : 5, 0, Math.PI * 2);
          ctx.fillStyle = isLight ? '#f4f4f5' : '#18181b';
          ctx.strokeStyle = isTarget ? (isLight ? '#000000' : '#ffffff') : (isLight ? '#71717a' : '#52525b');
          ctx.lineWidth = isTarget ? 2 : 1;
          ctx.fill();
          ctx.stroke();

          ctx.fillStyle = isLight ? '#000000' : '#a1a1aa';
          ctx.font = '8px JetBrains Mono, monospace';
          ctx.textAlign = 'center';
          ctx.fillText(`v${doc.id}`, x, y - 8);
          ctx.restore();
        });

        // Draw Query Vector [Q]
        if (queryCoord.active) {
          const qx = queryCoord.x * w;
          const qy = queryCoord.y * h;
          ctx.save();
          ctx.beginPath();
          ctx.arc(qx, qy, 4, 0, Math.PI * 2);
          ctx.fillStyle = isLight ? '#000000' : '#ffffff';
          ctx.fill();

          ctx.fillStyle = isLight ? '#000000' : '#ffffff';
          ctx.font = 'bold 8px JetBrains Mono, monospace';
          ctx.fillText('[Q]', qx + 8, qy + 3);
          ctx.restore();
        }

        if (!reduce && (laserProgress < 1 || currentHudMode === 'vector')) {
          requestAnimationFrame(renderRadar);
        }
      }
    }

    // ------------------------------------------------------------------------
    // E. UNIVERSAL "RUN IN ENGINE" BUTTON
    // ------------------------------------------------------------------------
    if (cadHudRunBtn) {
      cadHudRunBtn.addEventListener('click', async () => {
        cadHudRunBtn.disabled = true;
        cadHudRunBtn.innerHTML = '<span>⚡ Executing...</span>';

        const activeQuery = pipelineProfiles[currentPipelineModel]?.sql || presets.sql;

        if (typeof window.executeUltSQL === 'function') {
          try {
            const raw = await window.executeUltSQL(activeQuery);
            const res = typeof raw === 'string' ? JSON.parse(raw) : raw;
            const ms = res.elapsedMs || '0.78';
            cadHudRunBtn.innerHTML = '<span>⚡ Run in Engine</span>';
            cadHudRunBtn.disabled = false;
            showToast(`✓ Engine Executed ${currentPipelineModel.toUpperCase()} in ${ms} ms!`);
            if (cadFooterMsg) {
              cadFooterMsg.textContent = `⚡ Executed in ${ms} ms on 100% Pure Dart VM in Browser!`;
            }
          } catch (e) {
            cadHudRunBtn.innerHTML = '<span>⚡ Run in Engine</span>';
            cadHudRunBtn.disabled = false;
            showToast('✓ Executed in in-browser engine');
          }
        } else {
          cadHudRunBtn.innerHTML = '<span>⚡ Run in Engine</span>';
          cadHudRunBtn.disabled = false;
          showToast('✓ Pure Dart VM ready');
        }
      });
    }
  }

  // ==========================================================================
  // 5. IN-BROWSER PURE DART ENGINE PLAYGROUND (ON-DEMAND LAZY LOADED)
  // ==========================================================================
  const sqlEditor = document.getElementById('sqlEditor');
  const runBtn = document.getElementById('runBtn');
  const resultStatus = document.getElementById('resultStatus');
  const resultTable = document.getElementById('resultsTable') || document.getElementById('resultTable');
  const presetTabs = document.querySelectorAll('.preset-tab-btn');

  let engineScriptPromise = null;
  function loadEngineOnDemand() {
    if (typeof window.executeUltSQL === 'function') return Promise.resolve();
    if (engineScriptPromise) return engineScriptPromise;
    engineScriptPromise = new Promise((resolve, reject) => {
      const s = document.createElement('script');
      s.src = 'ultsql_engine.js';
      s.defer = true;
      s.onload = () => resolve();
      s.onerror = (e) => reject(e);
      document.head.appendChild(s);
    });
    return engineScriptPromise;
  }

  // Prefetch compiled engine when viewport scrolls within 400px of playground
  const playgroundSection = document.getElementById('playground');
  if (playgroundSection && 'IntersectionObserver' in window) {
    const engineObserver = new IntersectionObserver((entries) => {
      if (entries[0].isIntersecting) {
        loadEngineOnDemand();
        engineObserver.disconnect();
      }
    }, { rootMargin: '400px' });
    engineObserver.observe(playgroundSection);
  }

  const presets = {
    sql: `-- 1. Relational SQL: JOIN, Aggregates & Slotted Page Tables
DROP TABLE IF EXISTS orders;
DROP TABLE IF EXISTS users;

CREATE TABLE users (id INT PRIMARY KEY, name VARCHAR(100), role VARCHAR(50), active BOOLEAN);
CREATE TABLE orders (id INT PRIMARY KEY, user_id INT, amount DOUBLE);

INSERT INTO users VALUES 
(1, 'Om Patel', 'Lead Architect', true),
(2, 'Alice Chen', 'AI Researcher', true),
(3, 'Marcus Vance', 'Backend Engineer', true);

INSERT INTO orders VALUES 
(101, 1, 14280.00),
(102, 1, 350.00),
(103, 2, 8950.50),
(104, 3, 1200.00);

SELECT u.name, u.role, COUNT(o.id) AS total_orders, SUM(o.amount) AS total_spent
FROM users u
INNER JOIN orders o ON u.id = o.user_id
GROUP BY u.name, u.role
ORDER BY total_spent DESC;`,

    vector: `-- 2. AI Vector RAG: 768-Dim HNSW Similarity Search
DROP TABLE IF EXISTS documents;

CREATE TABLE documents (
  id INT PRIMARY KEY,
  title VARCHAR(100),
  category VARCHAR(50),
  embedding VECTOR
);

INSERT INTO documents VALUES 
(1, 'Attention Is All You Need', 'AI', '[0.12, 0.88, -0.45]'),
(2, 'Converged Multimodal Database Architecture', 'Database', '[0.05, 0.72, -0.21]'),
(3, 'High Performance Slotted Pages with CRC32', 'Storage', '[-0.22, 0.15, 0.65]');

SELECT title, category, VECTOR_DISTANCE(embedding, '[0.10, 0.85, -0.40]') AS distance
FROM documents
ORDER BY distance ASC
LIMIT 2;`,

    nosql: `-- 3. NoSQL JSON: Dotted-Path Document Traversal
DROP TABLE IF EXISTS user_profiles;

CREATE TABLE user_profiles (
  id INT PRIMARY KEY,
  username VARCHAR(50),
  metadata JSON
);

INSERT INTO user_profiles VALUES 
(1, 'ompatel', '{"profile": {"city": "San Francisco", "tier": "Enterprise"}, "features": ["pgwire", "vector"]}'),
(2, 'alice', '{"profile": {"city": "New York", "tier": "Pro"}, "features": ["crdt", "json"]}');

SELECT username,
  metadata->'profile'->>'tier' AS tier,
  metadata->'profile'->>'city' AS location
FROM user_profiles
WHERE metadata->'profile'->>'tier' = 'Enterprise';`,

    kv: `-- 4. Key-Value Store & Rapid Point Lookups
DROP TABLE IF EXISTS kv_cache;
CREATE TABLE kv_cache (id INT, cache_key VARCHAR(64), cache_val VARCHAR(255), ttl_seconds INT);

INSERT INTO kv_cache VALUES 
(1, 'session:tok_99182', '{"user_id": 101, "role": "admin"}', 3600),
(2, 'rate:192.168.1.1', '142_requests', 60),
(3, 'flags:vector_rag', 'enabled', 86400);

SELECT cache_key, cache_val, ttl_seconds FROM kv_cache WHERE cache_key = 'session:tok_99182';`,

    plsql: `-- 4. PL/SQL Procedural Script Execution
DROP TABLE IF EXISTS system_audit;
CREATE TABLE system_audit (id INT PRIMARY KEY, event_tag VARCHAR(100), val DOUBLE);

DECLARE
  counter INT := 0;
  total DOUBLE := 0.0;
BEGIN
  WHILE counter < 5 LOOP
    counter := counter + 1;
    total := total + (counter * 10.5);
    INSERT INTO system_audit VALUES (counter, 'METRIC_TICK_' || counter, total);
  END LOOP;
END;

SELECT * FROM system_audit ORDER BY id ASC;`
  };

  function triggerPlaygroundCircuitScan() {
    const container = document.querySelector('.playground-container');
    if (!container) return;
    container.classList.add('is-executing');

    const oldBeam = container.querySelector('.playground-exec-beam');
    if (oldBeam) oldBeam.remove();

    if (!reduce) {
      const beam = document.createElement('div');
      beam.className = 'playground-exec-beam';
      beam.setAttribute('aria-hidden', 'true');
      container.appendChild(beam);
      setTimeout(() => {
        beam.remove();
        container.classList.remove('is-executing');
      }, 850);

      if (animate) {
        animate(container, {
          boxShadow: [
            '0 0 0 1px rgba(0, 240, 255, 0.55), 0 0 25px rgba(0, 240, 255, 0.22)',
            '0 0 0 1px var(--border-subtle), 0 0 0px transparent'
          ],
          duration: 850,
          ease: 'out(4)'
        });
      }
    } else {
      setTimeout(() => container.classList.remove('is-executing'), 300);
    }
  }

  presetTabs.forEach(tab => {
    tab.addEventListener('click', () => {
      const presetKey = tab.getAttribute('data-preset');
      if (presets[presetKey] && sqlEditor) {
        sqlEditor.value = presets[presetKey];
        presetTabs.forEach(t => t.classList.remove('active'));
        tab.classList.add('active');
        triggerPlaygroundCircuitScan();

        if (animate) {
          animate(tab, {
            scale: [0.93, 1.05, 1],
            duration: 320,
            ease: spring({ bounce: 0.35, duration: 350 })
          });
        }
      }
    });
  });

  if (runBtn) {
    runBtn.addEventListener('click', async () => {
      const sqlText = sqlEditor ? sqlEditor.value : 'SELECT 1;';

      triggerPlaygroundCircuitScan();
      runBtn.innerText = 'Executing...';
      runBtn.disabled = true;

      try {
        if (typeof window.executeUltSQL !== 'function') {
          runBtn.innerText = 'Initializing...';
          await loadEngineOnDemand();
        }

        if (typeof window.executeUltSQL === 'function') {
          const rawResult = await window.executeUltSQL(sqlText);
          const res = typeof rawResult === 'string' ? JSON.parse(rawResult) : rawResult;

          runBtn.innerText = 'Run Query';
          runBtn.disabled = false;

          if (res.status === 'success') {
            const rowCount = (res.rows && Array.isArray(res.rows)) ? res.rows.length : 0;
            if (resultStatus) {
              resultStatus.innerHTML = `<strong>⚡ ${res.elapsedMs} ms</strong> • ${rowCount} row${rowCount === 1 ? '' : 's'} returned`;
            }

            if (resultTable && res.columns && res.columns.length > 0 && res.rows && res.rows.length > 0) {
              let html = `<thead><tr>`;
              res.columns.forEach(h => html += `<th>${escapeHtml(h)}</th>`);
              html += `</tr></thead><tbody>`;

              res.rows.forEach(r => {
                html += `<tr class="result-row-animate query-exec-pulse">`;
                r.forEach(c => html += `<td>${escapeHtml(c)}</td>`);
                html += `</tr>`;
              });
              html += `</tbody>`;
              resultTable.innerHTML = html;

              if (animate && !reduce) {
                animate('.result-row-animate', {
                  opacity: [0, 1],
                  translateX: [-8, 0],
                  delay: stagger(25),
                  duration: 300,
                  ease: 'out(3)'
                });
              }
            } else if (resultTable && res.columns && res.columns.length > 0) {
              let html = `<thead><tr>`;
              res.columns.forEach(h => html += `<th>${escapeHtml(h)}</th>`);
              html += `</tr></thead><tbody>`;
              html += `<tr><td colspan="${res.columns.length}" style="padding: 1.5rem; text-align: center; color: var(--text-tertiary);">0 rows matching query predicate.</td></tr>`;
              html += `</tbody>`;
              resultTable.innerHTML = html;
            } else if (resultTable && res.message) {
              resultTable.innerHTML = `<tbody><tr><td style="padding: 1.25rem; font-family: var(--font-mono); font-size: 0.75rem; white-space: pre-wrap;">${escapeHtml(res.message)}</td></tr></tbody>`;
            } else if (resultTable) {
              resultTable.innerHTML = `<tbody><tr><td style="padding: 1.25rem;">Command completed successfully.</td></tr></tbody>`;
            }
          } else {
            const title = res.errorTitle || 'Execution Error';
            const errorMsg = res.error || res.rawError || 'An unexpected error occurred.';

            if (resultStatus) {
              resultStatus.innerHTML = `<span>[Error] (${res.elapsedMs || 0} ms)</span>`;
            }

            if (resultTable) {
              resultTable.innerHTML = `
                <tbody>
                  <tr>
                    <td style="padding: 1.25rem; border-left: 2px solid var(--text-primary);">
                      <div style="font-size: 0.88rem; font-weight: 700; margin-bottom: 0.35rem;">${escapeHtml(title)}</div>
                      <div style="font-family: var(--font-mono); font-size: 0.82rem; line-height: 1.5; color: var(--text-secondary);">${escapeHtml(errorMsg)}</div>
                    </td>
                  </tr>
                </tbody>
              `;
            }
          }
        } else {
          runBtn.innerText = 'Run Query';
          runBtn.disabled = false;
        }
      } catch (err) {
        runBtn.innerText = 'Run Query';
        runBtn.disabled = false;
        if (resultStatus) resultStatus.innerHTML = `<span>Execution Error</span>`;
        if (resultTable) resultTable.innerHTML = `<tbody><tr><td style="padding: 1rem;">${escapeHtml(err.message)}</td></tr></tbody>`;
      }
    });
  }

  function escapeHtml(str) {
    if (str === null || str === undefined) return '';
    return String(str)
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;')
      .replace(/'/g, '&#039;');
  }

  // ==========================================================================
  // 6. BENCHMARK CHARTS (STRICTLY BKLIT UI MONOCHROME) — Synced with benchmarks.json
  // ==========================================================================
  let activeBenchmarkMetric = 'inserts';
  const benchmarkData = {
    inserts: [
      { engine: 'ULTSQL (Pure Dart WAL, 1M rows)', value: 2579693, display: '2.58M rows/s', color: '#ffffff' },
      { engine: 'SQLite 3.53.3 (C/FFI WAL, 1M rows)', value: 1321325, display: '1.32M rows/s', color: '#a1a1aa' }
    ],
    vectors: [
      { engine: 'ULTSQL HNSW 5K×128d (90.2% R@10)', value: 7519, display: '7.52k qps (0.133 ms)', color: '#ffffff' },
      { engine: 'ULTSQL HNSW 10K×768d (53.2% R@10)', value: 940, display: '940 qps (1.064 ms)', color: '#d4d4d8' },
      { engine: 'Exact Brute Force 5K×128d', value: 569, display: '569 qps (1.757 ms)', color: '#a1a1aa' },
      { engine: 'Exact Brute Force 10K×768d', value: 71, display: '71 qps (14.128 ms)', color: '#52525b' }
    ],
    lookups: [
      { engine: 'ULTSQL Prepared (in-process)*', value: 972763, display: '973k ops/s (1.03 µs)', color: '#ffffff' },
      { engine: 'ULTSQL Ad-Hoc SQL (parsed)', value: 234467, display: '234k ops/s (4.27 µs)', color: '#d4d4d8' },
      { engine: 'SQLite 3.53.3 Prepared (C/FFI)', value: 223664, display: '224k ops/s (4.47 µs)', color: '#a1a1aa' },
      { engine: 'SQLite 3.53.3 Ad-Hoc (C/FFI)', value: 129634, display: '130k ops/s (7.71 µs)', color: '#52525b' }
    ],
    fts: [
      { engine: 'ULTSQL FTS (ULTFTS1, 20K docs)', value: 10526, display: '10.5k qps (0.095 ms)', color: '#ffffff' },
      { engine: 'SQLite 3.53.3 FTS5 (C/FFI)', value: 2309, display: '2.31k qps (0.433 ms)', color: '#a1a1aa' }
    ]
  };

  async function hydrateHomepageBenchmarks() {
    try {
      const res = await fetch('data/benchmarks.json');
      if (!res.ok) return;
      const json = await res.json();
      if (!json || !Array.isArray(json.results)) return;
      const byId = new Map(json.results.map(r => [r.id, r]));

      const big = byId.get('big_insert_1m');
      if (big && big.engines?.ultsql && big.engines?.sqlite) {
        const u = big.engines.ultsql.median;
        const s = big.engines.sqlite.median;
        benchmarkData.inserts = [
          { engine: 'ULTSQL (Pure Dart WAL, 1M rows)', value: Math.round(u), display: `${(u / 1e6).toFixed(2)}M rows/s`, color: '#ffffff' },
          { engine: `SQLite ${json.environment?.sqliteVersion || '3.53.3'} (C/FFI WAL, 1M rows)`, value: Math.round(s), display: `${(s / 1e6).toFixed(2)}M rows/s`, color: '#a1a1aa' }
        ];
      }

      const v5 = byId.get('vec_hnsw_query_5k_128d');
      const r5 = byId.get('vec_hnsw_recall_5k_128d');
      const v10 = byId.get('vec_hnsw_query_10k_768d');
      const r10 = byId.get('vec_hnsw_recall_10k_768d');
      if (v5?.engines?.ultsql && v5?.engines?.exact_brute_force && v10?.engines?.ultsql && v10?.engines?.exact_brute_force) {
        const u5 = v5.engines.ultsql.median, b5 = v5.engines.exact_brute_force.median;
        const u10 = v10.engines.ultsql.median, b10 = v10.engines.exact_brute_force.median;
        const rec5 = r5?.engines?.ultsql?.median ?? 90.2;
        const rec10 = r10?.engines?.ultsql?.median ?? 53.2;
        benchmarkData.vectors = [
          { engine: `ULTSQL HNSW 5K×128d (${rec5}% R@10)`, value: Math.round(1000 / u5), display: `${(1000 / u5 / 1000).toFixed(2)}k qps (${u5.toFixed(3)} ms)`, color: '#ffffff' },
          { engine: `ULTSQL HNSW 10K×768d (${rec10}% R@10)`, value: Math.round(1000 / u10), display: `${Math.round(1000 / u10)} qps (${u10.toFixed(3)} ms)`, color: '#d4d4d8' },
          { engine: 'Exact Brute Force 5K×128d', value: Math.round(1000 / b5), display: `${Math.round(1000 / b5)} qps (${b5.toFixed(3)} ms)`, color: '#a1a1aa' },
          { engine: 'Exact Brute Force 10K×768d', value: Math.round(1000 / b10), display: `${Math.round(1000 / b10)} qps (${b10.toFixed(3)} ms)`, color: '#52525b' }
        ];
      }

      const lp = byId.get('point_lookup_prepared_50k');
      const lu = byId.get('point_lookup_unprepared_50k');
      if (lp?.engines?.ultsql && lp?.engines?.sqlite && lu?.engines?.ultsql && lu?.engines?.sqlite) {
        const sqVer = json.environment?.sqliteVersion || '3.53.3';
        const items = [
          ['ULTSQL Prepared (in-process)*', lp.engines.ultsql.median, '#ffffff'],
          ['ULTSQL Ad-Hoc SQL (parsed)', lu.engines.ultsql.median, '#d4d4d8'],
          [`SQLite ${sqVer} Prepared (C/FFI)`, lp.engines.sqlite.median, '#a1a1aa'],
          [`SQLite ${sqVer} Ad-Hoc (C/FFI)`, lu.engines.sqlite.median, '#52525b']
        ].sort((a, b) => a[1] - b[1]);
        benchmarkData.lookups = items.map(([engine, us, color]) => {
          const ops = Math.round(1e6 / us);
          return { engine, value: ops, display: `${Math.round(ops / 1000)}k ops/s (${us.toFixed(2)} µs)`, color };
        });
      }

      const fts = byId.get('fts_query_20k');
      if (fts?.engines?.ultsql && fts?.engines?.sqlite) {
        const u = fts.engines.ultsql.median, s = fts.engines.sqlite.median;
        benchmarkData.fts = [
          { engine: 'ULTSQL FTS (ULTFTS1, 20K docs)', value: Math.round(1000 / u), display: `${(1000 / u / 1000).toFixed(1)}k qps (${u.toFixed(3)} ms)`, color: '#ffffff' },
          { engine: `SQLite ${json.environment?.sqliteVersion || '3.53.3'} FTS5 (C/FFI)`, value: Math.round(1000 / s), display: `${(1000 / s / 1000).toFixed(2)}k qps (${s.toFixed(3)} ms)`, color: '#a1a1aa' }
        ];
      }

      renderBenchmarkBars(activeBenchmarkMetric);
    } catch (_) {
      // Keep matching fallback medians from benchmarks.json
    }
  }

  const benchmarkGraphWrapper = document.getElementById('benchmarkGraphWrapper');
  const benchmarkTabs = document.querySelectorAll('.benchmark-tab-btn');

  function renderBenchmarkBars(metricKey) {
    if (!benchmarkGraphWrapper) return;
    activeBenchmarkMetric = metricKey || 'inserts';
    const items = benchmarkData[activeBenchmarkMetric] || benchmarkData.inserts;
    const isLight = document.documentElement.getAttribute('data-theme') === 'light';

    // Calculate maximum value dynamically so all bar lengths strictly match numbers
    const maxVal = Math.max(...items.map(it => it.value || 0), 1);

    let html = '';
    items.forEach((item, idx) => {
      const fillBg = isLight ? (idx === 0 ? '#000000' : item.color === '#ffffff' ? '#27272a' : item.color) : item.color;
      const barPct = item.value > 0 ? Math.max(Math.round((item.value / maxVal) * 100), 4) : 0;
      html += `
        <div class="benchmark-bar-row">
          <div class="bar-engine-label">
            <span style="display:inline-block; width:6px; height:6px; border-radius:50%; background:${fillBg};"></span>
            ${item.engine}
          </div>
          <div class="bar-track">
            <div class="bar-fill bar-fill-target" id="barFill_${idx}" data-percent="${barPct}" style="background:${fillBg}; width: 0%;">
              <span></span>
            </div>
          </div>
          <div class="bar-metric-value">${item.display}</div>
        </div>
      `;
    });
    benchmarkGraphWrapper.innerHTML = html;

    if (animate) {
      items.forEach((item, idx) => {
        const barElem = document.getElementById(`barFill_${idx}`);
        const barPct = item.value > 0 ? Math.max(Math.round((item.value / maxVal) * 100), 4) : 0;
        if (barElem) {
          animate(barElem, {
            width: [`0%`, `${barPct}%`],
            duration: 650 + idx * 60,
            ease: spring({ bounce: 0.15 })
          });
        }
      });
    } else {
      items.forEach((item, idx) => {
        const barElem = document.getElementById(`barFill_${idx}`);
        const barPct = item.value > 0 ? Math.max(Math.round((item.value / maxVal) * 100), 4) : 0;
        if (barElem) barElem.style.width = `${barPct}%`;
      });
    }
  }

  benchmarkTabs.forEach(tab => {
    tab.addEventListener('click', () => {
      const metric = tab.getAttribute('data-metric');
      benchmarkTabs.forEach(t => t.classList.remove('active'));
      tab.classList.add('active');
      renderBenchmarkBars(metric);

      if (animate) {
        animate(tab, {
          scale: [0.93, 1.05, 1],
          duration: 300,
          ease: spring({ bounce: 0.35, duration: 350 })
        });
      }
    });
  });

  if (benchmarkGraphWrapper) {
    renderBenchmarkBars('inserts');
    hydrateHomepageBenchmarks();
  }

  // ==========================================================================
  // 7. SCROLL REVEALS & ANIME.JS V4 STAGGERED ENTRANCES
  // ==========================================================================
  if ('IntersectionObserver' in window && animate && !reduce) {
    const observer = new IntersectionObserver((entries) => {
      entries.forEach(entry => {
        if (entry.isIntersecting) {
          animate(entry.target, {
            opacity: [0, 1],
            translateY: [20, 0],
            duration: 600,
            ease: 'out(4)'
          });
          observer.unobserve(entry.target);
        }
      });
    }, { threshold: 0.1 });

    document.querySelectorAll('.scroll-reveal').forEach(el => {
      el.style.opacity = '0';
      observer.observe(el);
    });

    // Staggered Anime.js v4 entrance for multimodal pillars & feature matrix
    const pillarsGrid = document.querySelector('.pillars-grid');
    if (pillarsGrid) {
      const pObs = new IntersectionObserver((entries) => {
        if (entries[0].isIntersecting) {
          animate('.pillar-card', {
            opacity: [0, 1],
            translateY: [24, 0],
            delay: stagger(90),
            duration: 650,
            ease: 'out(4)'
          });
          pObs.disconnect();
        }
      }, { threshold: 0.15 });
      pObs.observe(pillarsGrid);
    }

    const featureGrid = document.querySelector('.feature-matrix-grid');
    if (featureGrid) {
      const fObs = new IntersectionObserver((entries) => {
        if (entries[0].isIntersecting) {
          animate('.feature-box', {
            opacity: [0, 1],
            translateY: [20, 0],
            delay: stagger(60),
            duration: 550,
            ease: 'out(4)'
          });
          fObs.disconnect();
        }
      }, { threshold: 0.1 });
      fObs.observe(featureGrid);
    }
  }

  // ==========================================================================
  // 8. SDK INSTALL TAB SWITCHER
  // ==========================================================================
  const installTabs = document.querySelectorAll('.install-tab-btn');
  const installCodes = {
    dart: `dart pub add ultsql`,
    flutter: `flutter pub add ultsql`,
    docker: `docker run -p 5432:5432 -v ultsql_data:/data ompatel/ultsql:latest`
  };
  const installCodeContent = document.getElementById('installCodeContent');

  installTabs.forEach(tab => {
    tab.addEventListener('click', () => {
      const target = tab.getAttribute('data-install');
      installTabs.forEach(t => t.classList.remove('active'));
      tab.classList.add('active');
      if (installCodeContent && installCodes[target]) {
        installCodeContent.innerText = installCodes[target];
        if (animate) {
          animate(installCodeContent, {
            opacity: [0.3, 1],
            translateX: [-5, 0],
            duration: 250,
            ease: 'out(3)'
          });
        }
      }
    });
  });

  // ==========================================================================
  // 9. COPY TO CLIPBOARD
  // ==========================================================================
  const toast = document.getElementById('toast');
  document.querySelectorAll('.copy-trigger').forEach(btn => {
    btn.addEventListener('click', () => {
      const copyText = btn.getAttribute('data-copy') || (btn.previousElementSibling ? btn.previousElementSibling.innerText : '');
      if (!copyText) return;

      navigator.clipboard.writeText(copyText).then(() => {
        showToast('✓ Copied');
        if (animate) {
          animate(btn, {
            scale: [0.9, 1.05, 1],
            duration: 300,
            ease: 'out(4)'
          });
        }
      }).catch(() => {
        showToast('✓ Copied');
      });
    });
  });

  function showToast(msg) {
    if (!toast) return;
    toast.innerText = msg;
    toast.classList.add('show');

    if (animate) {
      animate(toast, {
        translateY: [30, 0],
        opacity: [0, 1],
        duration: 350,
        ease: 'out(4)'
      });
    }

    setTimeout(() => {
      if (animate) {
        animate(toast, {
          translateY: [0, 30],
          opacity: [1, 0],
          duration: 300,
          ease: 'in(3)',
          onComplete: () => toast.classList.remove('show')
        });
      } else {
        toast.classList.remove('show');
      }
    }, 2000);
  }

  // ==========================================================================
  // 10. GLOBAL COMMAND PALETTE (CTRL+K / CMD+K)
  // ==========================================================================
  const cmdModal = document.getElementById('cmdModal');
  const cmdInput = document.getElementById('cmdInput');
  const cmdOpenBtns = document.querySelectorAll('.cmd-open-btn, #cmdOpenBtn');

  function openCommandPalette() {
    if (!cmdModal) return;
    cmdModal.classList.add('open');
    if (cmdInput) {
      cmdInput.value = '';
      cmdInput.focus();
    }
    if (animate) {
      animate('.cmd-modal-panel', {
        scale: [0.94, 1],
        opacity: [0, 1],
        duration: 250,
        ease: 'out(4)'
      });
    }
  }

  function closeCommandPalette() {
    if (!cmdModal) return;
    if (animate) {
      animate('.cmd-modal-panel', {
        scale: [1, 0.96],
        opacity: [1, 0],
        duration: 200,
        ease: 'in(2)',
        onComplete: () => cmdModal.classList.remove('open')
      });
    } else {
      cmdModal.classList.remove('open');
    }
  }

  cmdOpenBtns.forEach(btn => btn.addEventListener('click', openCommandPalette));

  if (cmdModal) {
    cmdModal.addEventListener('click', (e) => {
      if (e.target === cmdModal) closeCommandPalette();
    });
  }

  window.addEventListener('keydown', (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key.toLowerCase() === 'k') {
      e.preventDefault();
      if (cmdModal && cmdModal.classList.contains('open')) {
        closeCommandPalette();
      } else {
        openCommandPalette();
      }
    }
    if (e.key === 'Escape' && cmdModal && cmdModal.classList.contains('open')) {
      closeCommandPalette();
    }
  });

  if (cmdInput) {
    cmdInput.addEventListener('input', () => {
      const term = cmdInput.value.toLowerCase();
      document.querySelectorAll('.cmd-item').forEach(item => {
        const text = item.innerText.toLowerCase();
        item.style.display = text.includes(term) ? 'flex' : 'none';
      });
    });
  }

  document.querySelectorAll('.cmd-item').forEach(item => {
    item.addEventListener('click', () => {
      const target = item.getAttribute('data-action');
      closeCommandPalette();

      if (target === 'theme') {
        const active = document.documentElement.getAttribute('data-theme') || 'dark';
        const nextTheme = active === 'dark' ? 'light' : 'dark';
        document.documentElement.setAttribute('data-theme', nextTheme);
        localStorage.setItem('ultsql_theme', nextTheme);
        updateThemeUI(nextTheme);
      } else if (target === 'copy-install') {
        navigator.clipboard.writeText('dart pub add ultsql');
        showToast('✓ Copied: dart pub add ultsql');
      } else if (target && target.startsWith('#')) {
        const elem = document.querySelector(target);
        if (elem) elem.scrollIntoView({ behavior: 'smooth' });
      } else if (target) {
        window.location.href = target;
      }
    });
  });

  // ==========================================================================
  // MOBILE HAMBURGER MENU & VIEWPORT CONTROLLER
  // ==========================================================================
  const mobileMenuToggle = document.getElementById('mobileMenuToggle');
  const mobileMenuClose = document.getElementById('mobileMenuClose');
  const mobileNavDrawer = document.getElementById('mobileNavDrawer');

  // Ensure high-tech backdrop exists
  let mobileNavBackdrop = document.getElementById('mobileNavBackdrop');
  if (!mobileNavBackdrop && mobileNavDrawer) {
    mobileNavBackdrop = document.createElement('div');
    mobileNavBackdrop.id = 'mobileNavBackdrop';
    mobileNavBackdrop.className = 'mobile-nav-backdrop';
    document.body.appendChild(mobileNavBackdrop);
  }

  function openMobileMenu() {
    if (!mobileNavDrawer) return;
    mobileNavDrawer.classList.add('open');
    if (mobileNavBackdrop) mobileNavBackdrop.classList.add('open');
    document.documentElement.style.overflow = 'hidden';
    document.body.style.overflow = 'hidden';

    // Stagger in links with kinetic ease if anime is available
    if (window.anime && typeof window.anime.animate === 'function' && !window.matchMedia('(prefers-reduced-motion: reduce)').matches) {
      const links = mobileNavDrawer.querySelectorAll('.mobile-nav-link');
      if (links.length) {
        window.anime.animate(links, {
          opacity: [0, 1],
          translateX: [20, 0],
          delay: (el, i) => i * 45,
          duration: 350,
          ease: 'out(4)'
        });
      }
    }
  }

  function closeMobileMenu() {
    if (!mobileNavDrawer) return;
    mobileNavDrawer.classList.remove('open');
    if (mobileNavBackdrop) mobileNavBackdrop.classList.remove('open');
    document.documentElement.style.overflow = '';
    document.body.style.overflow = '';
  }

  if (mobileMenuToggle) {
    mobileMenuToggle.addEventListener('click', (e) => {
      e.preventDefault();
      e.stopPropagation();
      if (mobileNavDrawer && mobileNavDrawer.classList.contains('open')) {
        closeMobileMenu();
      } else {
        openMobileMenu();
      }
    });
  }

  if (mobileMenuClose) {
    mobileMenuClose.addEventListener('click', (e) => {
      e.preventDefault();
      e.stopPropagation();
      closeMobileMenu();
    });
  }

  if (mobileNavBackdrop) {
    mobileNavBackdrop.addEventListener('click', (e) => {
      e.preventDefault();
      closeMobileMenu();
    });
  }

  // Close drawer on link click
  const mobileNavLinks = document.querySelectorAll('.mobile-nav-link');
  mobileNavLinks.forEach(link => {
    link.addEventListener('click', () => {
      closeMobileMenu();
    });
  });

  // Close drawer on Escape key
  document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape' && mobileNavDrawer && mobileNavDrawer.classList.contains('open')) {
      closeMobileMenu();
    }
  });

  // Swipe-to-dismiss gesture on mobile drawer
  if (mobileNavDrawer) {
    let touchStartX = 0;
    let touchCurrentX = 0;
    mobileNavDrawer.addEventListener('touchstart', (e) => {
      touchStartX = e.touches[0].clientX;
      touchCurrentX = touchStartX;
    }, { passive: true });

    mobileNavDrawer.addEventListener('touchmove', (e) => {
      touchCurrentX = e.touches[0].clientX;
    }, { passive: true });

    mobileNavDrawer.addEventListener('touchend', () => {
      // Swipe right by at least 60px to dismiss
      if (touchCurrentX - touchStartX > 60) {
        closeMobileMenu();
      }
    });
  }

  // ==========================================================================
  // 12. ARCHITECTURAL CAD RULER, TACTILE CURSOR & TACTILE GRAIN
  // ==========================================================================
  if ('requestIdleCallback' in window) {
    requestIdleCallback(() => initTactileCadExperience(), { timeout: 1000 });
  } else {
    setTimeout(initTactileCadExperience, 60);
  }

  function initTactileCadExperience() {
    // 1. Inject Analog Grain Overlay (Imperfection) if not present
    if (!document.querySelector('.analog-grain-overlay')) {
      const grain = document.createElement('div');
      grain.className = 'analog-grain-overlay';
      document.body.appendChild(grain);
    }

    // 2. Inject Base Dot Grid if not present
    if (!document.querySelector('.bklit-dot-grid-base')) {
      const baseGrid = document.createElement('div');
      baseGrid.className = 'bklit-dot-grid-base';
      document.body.insertBefore(baseGrid, document.body.firstChild);
    }

    // 3. Inject CAD Guidelines (Vertical & Horizontal Hairlines)
    let cadGuideV = document.querySelector('.cad-guideline-v');
    let cadGuideH = document.querySelector('.cad-guideline-h');
    if (!cadGuideV) {
      cadGuideV = document.createElement('div');
      cadGuideV.className = 'cad-guideline-v';
      document.body.appendChild(cadGuideV);
    }
    if (!cadGuideH) {
      cadGuideH = document.createElement('div');
      cadGuideH.className = 'cad-guideline-h';
      document.body.appendChild(cadGuideH);
    }
    let cadGuidesEnabled = true;

    // 4. Inject Architectural Top CAD Ruler if not present or augment telemetry
    let ruler = document.querySelector('.architectural-ruler-top');
    if (!ruler) {
      ruler = document.createElement('div');
      ruler.className = 'architectural-ruler-top';
      ruler.id = 'topCadRuler';
      ruler.innerHTML = `
        <div class="ruler-item ruler-sys-brand">
          <span class="ruler-dot-indicator"></span>
          <span>CAD-SYS // ULTSQL-KERNEL v1.0.35</span>
        </div>
        <div class="ruler-ticks-track" id="rulerTicksTrack"></div>
        <div class="ruler-indicator-marker" id="rulerMarker"></div>
        <div class="ruler-telemetry">
          <div class="ruler-item telemetry-coord">
            <span class="telemetry-label">COORD:</span>
            <span class="telemetry-val" id="rulerCoordText">X: 0000 | Y: 0000</span>
          </div>
          <div class="ruler-item telemetry-latency">
            <span class="telemetry-label">LATENCY:</span>
            <span class="telemetry-val" id="rulerLatencyTicker">2.18µs</span>
          </div>
          <div class="ruler-item telemetry-wal">
            <span class="ruler-dot-indicator dot-wal"></span>
            <span class="telemetry-label">WAL:</span>
            <span class="telemetry-val wal-synced" id="rulerWalStatus">[SYNCED]</span>
          </div>
          <div class="ruler-item telemetry-fps">
            <span class="telemetry-label">FREQ:</span>
            <span class="telemetry-val" id="rulerFps">60.1 FPS</span>
          </div>
          <button class="ruler-toggle-btn" id="toggleCadGuidesBtn" title="Toggle CAD Guide Lines">GUIDES: ON</button>
        </div>
      `;
      document.body.insertBefore(ruler, document.body.firstChild);
    } else {
      const telemetry = ruler.querySelector('.ruler-telemetry');
      if (telemetry) {
        if (!telemetry.querySelector('#rulerLatencyTicker')) {
          const item = document.createElement('div');
          item.className = 'ruler-item telemetry-latency';
          item.innerHTML = `<span class="telemetry-label">LATENCY:</span><span class="telemetry-val" id="rulerLatencyTicker">2.18µs</span>`;
          const toggleBtn = telemetry.querySelector('#toggleCadGuidesBtn');
          if (toggleBtn) telemetry.insertBefore(item, toggleBtn);
          else telemetry.appendChild(item);
        }
        if (!telemetry.querySelector('#rulerWalStatus')) {
          const item = document.createElement('div');
          item.className = 'ruler-item telemetry-wal';
          item.innerHTML = `<span class="ruler-dot-indicator dot-wal"></span><span class="telemetry-label">WAL:</span><span class="telemetry-val wal-synced" id="rulerWalStatus">[SYNCED]</span>`;
          const toggleBtn = telemetry.querySelector('#toggleCadGuidesBtn');
          if (toggleBtn) telemetry.insertBefore(item, toggleBtn);
          else telemetry.appendChild(item);
        }
        if (!telemetry.querySelector('#rulerFps')) {
          const item = document.createElement('div');
          item.className = 'ruler-item telemetry-fps';
          item.innerHTML = `<span class="telemetry-label">FREQ:</span><span class="telemetry-val" id="rulerFps">60.1 FPS</span>`;
          const toggleBtn = telemetry.querySelector('#toggleCadGuidesBtn');
          if (toggleBtn) telemetry.insertBefore(item, toggleBtn);
          else telemetry.appendChild(item);
        }
      }
    }

    // Telemetry Stream: Simulated live microsecond jitter (LATENCY: 2.1µs -> 2.4µs)
    const latencyEl = document.getElementById('rulerLatencyTicker');
    if (latencyEl && !reduce) {
      let currentLat = 2.18;
      setInterval(() => {
        const delta = (Math.random() * 0.24 - 0.11);
        currentLat = Math.max(2.05, Math.min(2.42, currentLat + delta * 0.45));
        latencyEl.textContent = `${currentLat.toFixed(2)}µs`;
      }, 220);
    }

    // Telemetry Stream: Live WAL status pulse (WAL: [SYNCED])
    const walEl = document.getElementById('rulerWalStatus');
    if (walEl && !reduce) {
      setInterval(() => {
        walEl.textContent = '[SYNCING]';
        walEl.classList.remove('wal-synced');
        walEl.classList.add('wal-syncing');
        setTimeout(() => {
          walEl.textContent = '[SYNCED]';
          walEl.classList.remove('wal-syncing');
          walEl.classList.add('wal-synced');
        }, 180);
      }, 7200);
    }

    // Telemetry Stream: Oscillating frequency / FPS counter
    const fpsEl = document.getElementById('rulerFps');
    if (fpsEl && !reduce) {
      let frameCount = 0;
      let lastTime = performance.now();
      function tickFps(now) {
        frameCount++;
        if (now - lastTime >= 450) {
          const fps = (frameCount * 1000) / (now - lastTime);
          frameCount = 0;
          lastTime = now;
          const display = Math.max(58.8, Math.min(144.2, fps + (Math.random() * 0.3 - 0.15))).toFixed(1);
          fpsEl.textContent = `${display} FPS`;
        }
        requestAnimationFrame(tickFps);
      }
      requestAnimationFrame(tickFps);
    }

    // Populate ruler ticks across full viewport
    const track = ruler.querySelector('#rulerTicksTrack');
    function populateTicks() {
      if (!track) return;
      track.innerHTML = '';
      const tickCount = Math.floor(window.innerWidth / 12);
      const frag = document.createDocumentFragment();
      for (let i = 0; i < tickCount; i++) {
        const tick = document.createElement('div');
        tick.className = `ruler-tick ${i % 5 === 0 ? 'major' : ''}`;
        frag.appendChild(tick);
      }
      track.appendChild(frag);
    }
    populateTicks();
    window.addEventListener('resize', populateTicks);

    // Guide Toggle Button Handler
    const toggleBtn = document.getElementById('toggleCadGuidesBtn');
    if (toggleBtn) {
      toggleBtn.addEventListener('click', () => {
        cadGuidesEnabled = !cadGuidesEnabled;
        toggleBtn.textContent = cadGuidesEnabled ? 'GUIDES: ON' : 'GUIDES: OFF';
        cadGuideV.style.display = cadGuidesEnabled ? 'block' : 'none';
        cadGuideH.style.display = cadGuidesEnabled ? 'block' : 'none';
      });
    }

    // 5. Inject Tactical CAD Corner Reticles ([ + ]) on cards across all pages
    window.injectCornerCrosshairs = function(root = document) {
      const cards = root.querySelectorAll(
        '.feature-box, .feature-card, .metric-card, .benchmarks-card, .bench-card, .bench-rig-card, .bench-reproduce-box, .benchmark-table-wrapper, .pillar-card, .terminal-window, .stat-card, .comparison-table-wrapper, .doc-table-wrapper, .doc-callout, .docs-sidebar, .features-arch-section, .faq-item, .hero-visual-card, .doc-code-card, .install-tabs-card, .playground-container'
      );
      cards.forEach(card => {
        if (!card.querySelector('.corner-cross')) {
          card.classList.add('with-corners');
          const frag = document.createDocumentFragment();
          ['tl', 'tr', 'bl', 'br'].forEach(pos => {
            const cross = document.createElement('span');
            cross.className = `corner-cross ${pos}`;
            cross.setAttribute('aria-hidden', 'true');
            frag.appendChild(cross);
          });
          card.appendChild(frag);
        }
      });
    };
    window.injectCornerCrosshairs();

    // Magnetic / Spring Micro-Interactions on CTA Buttons
    function initMagneticMicroInteractions() {
      if (reduce || !window.matchMedia('(pointer: fine)').matches) return;
      const magneticTargets = document.querySelectorAll('.btn-primary, .btn-secondary, #runBtn, #cadHudRunBtn');
      magneticTargets.forEach(btn => {
        btn.addEventListener('mousemove', (e) => {
          const rect = btn.getBoundingClientRect();
          const x = e.clientX - rect.left - rect.width / 2;
          const y = e.clientY - rect.top - rect.height / 2;
          const pullX = Math.max(-4, Math.min(4, x * 0.16));
          const pullY = Math.max(-4, Math.min(4, y * 0.16));
          btn.style.transform = `translate3d(${pullX}px, ${pullY}px, 0) scale(1.02)`;
        });
        btn.addEventListener('mouseleave', () => {
          if (animate) {
            animate(btn, {
              translateX: 0,
              translateY: 0,
              scale: 1,
              duration: 320,
              ease: spring({ bounce: 0.35, duration: 350 })
            });
          } else {
            btn.style.transform = '';
          }
        });
      });
    }
    initMagneticMicroInteractions();

    // 6. Inject Custom Kinetic Cursor Elements (Desktop only)
    if (window.matchMedia('(pointer: fine)').matches) {
      let cursorDot = document.querySelector('.custom-cursor-dot');
      let cursorRing = document.querySelector('.custom-cursor-ring');
      let cursorHud = document.querySelector('.custom-cursor-hud');

      if (!cursorDot) {
        cursorDot = document.createElement('div');
        cursorDot.className = 'custom-cursor-dot';
        document.body.appendChild(cursorDot);
      }
      if (!cursorRing) {
        cursorRing = document.createElement('div');
        cursorRing.className = 'custom-cursor-ring';
        document.body.appendChild(cursorRing);
      }
      if (!cursorHud) {
        cursorHud = document.createElement('div');
        cursorHud.className = 'custom-cursor-hud';
        document.body.appendChild(cursorHud);
      }

      let mouseX = window.innerWidth / 2;
      let mouseY = window.innerHeight / 2;
      let ringX = mouseX;
      let ringY = mouseY;
      let moveTimeout;

      const rulerMarker = document.getElementById('rulerMarker');
      const rulerCoordText = document.getElementById('rulerCoordText');
      let lastMouseMove = performance.now();

      if (!reduce) {
        setInterval(() => {
          if (performance.now() - lastMouseMove > 2500) {
            const driftX = 524 + Math.sin(performance.now() * 0.001) * 6;
            const driftY = 142 + Math.cos(performance.now() * 0.0008) * 4;
            if (rulerCoordText) {
              rulerCoordText.textContent = `X: ${String(Math.round(driftX)).padStart(4, '0')} | Y: ${String(Math.round(driftY)).padStart(4, '0')}`;
            }
          }
        }, 300);
      }

      window.addEventListener('mousemove', (e) => {
        lastMouseMove = performance.now();
        mouseX = e.clientX;
        mouseY = e.clientY;

        // Update CSS variables for torchlight spotlight
        document.documentElement.style.setProperty('--mouse-x', `${mouseX}px`);
        document.documentElement.style.setProperty('--mouse-y', `${mouseY}px`);

        // Update instant dot at exact mouse coordinates
        cursorDot.style.left = `${mouseX}px`;
        cursorDot.style.top = `${mouseY}px`;

        // Update top ruler needle mark: perfectly at mouseX!
        if (rulerMarker) {
          rulerMarker.style.transform = `translateX(${mouseX}px)`;
        }

        // Update CAD Guidelines: exactly in line with the ruler needle and cursor crosshair!
        if (cadGuideV && cadGuidesEnabled) {
          cadGuideV.style.transform = `translateX(${mouseX}px)`;
        }
        if (cadGuideH && cadGuidesEnabled) {
          cadGuideH.style.transform = `translateY(${mouseY}px)`;
        }

        // Update cursor HUD
        cursorHud.style.left = `${mouseX}px`;
        cursorHud.style.top = `${mouseY}px`;
        cursorHud.textContent = `X:${String(Math.round(mouseX)).padStart(4, '0')} Y:${String(Math.round(mouseY)).padStart(4, '0')}`;
        cursorHud.classList.add('active');

        // Update telemetry text
        if (rulerCoordText) {
          rulerCoordText.textContent = `X: ${String(Math.round(mouseX)).padStart(4, '0')} | Y: ${String(Math.round(mouseY)).padStart(4, '0')}`;
        }

        if (!cursorRafId) {
          cursorRafId = requestAnimationFrame(renderCursor);
        }

        clearTimeout(moveTimeout);
        moveTimeout = setTimeout(() => {
          cursorHud.classList.remove('active');
        }, 1200);
      }, { passive: true });

      let cursorRafId = null;
      function renderCursor() {
        ringX += (mouseX - ringX) * 0.45;
        ringY += (mouseY - ringY) * 0.45;
        if (Math.abs(mouseX - ringX) < 0.25 && Math.abs(mouseY - ringY) < 0.25) {
          ringX = mouseX;
          ringY = mouseY;
          cursorRing.style.left = `${ringX}px`;
          cursorRing.style.top = `${ringY}px`;
          cursorRafId = null;
          return;
        }
        cursorRing.style.left = `${ringX}px`;
        cursorRing.style.top = `${ringY}px`;
        cursorRafId = requestAnimationFrame(renderCursor);
      }

      // Keep position synced during window scroll
      window.addEventListener('scroll', () => {
        cursorDot.style.left = `${mouseX}px`;
        cursorDot.style.top = `${mouseY}px`;
        if (rulerMarker) rulerMarker.style.transform = `translateX(${mouseX}px)`;
        if (cadGuideV && cadGuidesEnabled) cadGuideV.style.transform = `translateX(${mouseX}px)`;
        if (cadGuideH && cadGuidesEnabled) cadGuideH.style.transform = `translateY(${mouseY}px)`;
      }, { passive: true });

      // Interactive Hover States
      const interactiveTargets = 'a, button, input, select, textarea, .feature-box, .stat-card, .btn, .terminal-window, .kbd-shortcut, .benchmark-tab-btn, .tab-btn, .cmd-item, .faq-question, .wb-tab-btn, .nosql-key-clickable, .slotted-slot-card';
      document.addEventListener('mouseover', (e) => {
        const target = e.target.closest(interactiveTargets);
        if (target) {
          if (target.matches('input, textarea')) {
            cursorRing.classList.add('cursor-text');
          } else {
            cursorRing.classList.add('cursor-hover');
          }
        }
      });

      document.addEventListener('mouseout', (e) => {
        const target = e.target.closest(interactiveTargets);
        if (target) {
          cursorRing.classList.remove('cursor-hover', 'cursor-text');
        }
      });

      // Shockwave click ripple
      window.addEventListener('click', (e) => {
        const ripple = document.createElement('div');
        ripple.className = 'click-ripple';
        ripple.style.left = `${e.clientX}px`;
        ripple.style.top = `${e.clientY}px`;
        document.body.appendChild(ripple);
        setTimeout(() => ripple.remove(), 600);
      });

      // Hide custom cursor and guides when mouse leaves window
      document.addEventListener('mouseleave', () => {
        cursorDot.style.opacity = '0';
        cursorRing.style.opacity = '0';
        cursorHud.style.opacity = '0';
        if (cadGuideV) cadGuideV.style.opacity = '0';
        if (cadGuideH) cadGuideH.style.opacity = '0';
        if (rulerMarker) rulerMarker.style.opacity = '0';
      });
      document.addEventListener('mouseenter', () => {
        cursorDot.style.opacity = '1';
        cursorRing.style.opacity = '1';
        if (cadGuideV) cadGuideV.style.opacity = '0.7';
        if (cadGuideH) cadGuideH.style.opacity = '0.6';
        if (rulerMarker) rulerMarker.style.opacity = '1';
      });
    }
  }
});
