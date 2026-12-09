// ====================== 测速端点开始 ======================
// 这一段也可以用 CFIP 优选IP测速 的「给 Worker 一键加测速端点」自动插入，不用手贴。
// 手动贴的话：整块复制（包括首尾注释和最外层那对大括号），
//             粘贴到 async fetch(request, env, ctx) { 的下一行。
// 两个端点：
//   /__gen204   回源 gstatic 的 generate_204，用来测「和代理工具一致」的延迟
//   /__speed    回源 Google 视频 CDN 大文件，用来测真实下载速度
// 可选参数：
//   mb=N    要拉多少 MB，1~200，默认 50（只对 /__speed 有效）
//   token=  如果你在 Worker 里设了 SPEED_TOKEN 环境变量，必须带对
{
  const 测速URL = new URL(request.url);

  // ------------------------------------------------------------------
  // 延迟探测端点：替客户端去请求一次 gstatic 的 generate_204，
  // 再把结果原样带回来。clash / Shadowrocket / sing-box 给节点测延迟
  // 用的就是 https://www.gstatic.com/generate_204 这个地址，所以走这里
  // 测出来的数字和你在代理工具里看到的几乎一致。
  // ------------------------------------------------------------------
  if (测速URL.pathname.toLowerCase() === '/__gen204') {
    const t0 = Date.now();
    let 上游码 = 0;
    try {
      const r = await globalThis.fetch('https://www.gstatic.com/generate_204', {
        redirect: 'manual',
        headers: { 'User-Agent': 'Mozilla/5.0 cfip-scanner' },
        cf: { cacheEverything: false, cacheTtl: 0 },
      });
      上游码 = r.status;
    } catch (e) {
      return new Response('gstatic 不可达: ' + e.message, {
        status: 502,
        headers: { 'Cache-Control': 'no-store' },
      });
    }
    return new Response(null, {
      status: 204,
      headers: {
        'X-G204-Status': String(上游码),
        'X-Upstream-Ms': String(Date.now() - t0),
        'Cache-Control': 'no-store, no-cache, must-revalidate',
      },
    });
  }

  if (测速URL.pathname.toLowerCase() === '/__speed') {

    if (env.SPEED_TOKEN && 测速URL.searchParams.get('token') !== env.SPEED_TOKEN) {
      return new Response('forbidden', { status: 403 });
    }

    const 请求MB = Math.min(200, Math.max(1, Number(测速URL.searchParams.get('mb')) || 50));
    const 字节数 = 请求MB * 1024 * 1024;
    const 静态CDN = 'https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb';
    const 视频CDN = [
      'https://redirector.gvt1.com/edgedl/android/repository/android-ndk-r27-windows.zip',
      'https://redirector.gvt1.com/edgedl/android/repository/emulator-windows_x64-11906825.zip',
      'https://redirector.gvt1.com/edgedl/android/repository/build-tools_r34-windows.zip',
    ];

    const 用静态 = 测速URL.searchParams.get('u') === 'dl';
    let 候选 = [静态CDN];
    if (!用静态) {
      const 起始 = (Number(测速URL.searchParams.get('n')) || 0) % 视频CDN.length;
      候选 = 视频CDN.slice(起始).concat(视频CDN.slice(0, 起始));
    }

    let 上游响应 = null;
    let 落地地址 = '';
    for (const 地址 of 候选) {
      try {
        const r = await globalThis.fetch(地址, {
          redirect: 'follow',
          headers: {
            'Range': `bytes=0-${字节数 - 1}`,
            'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36',
            'Accept': '*/*',
            'Accept-Language': 'en-US,en;q=0.9',
          },
          cf: { cacheEverything: false, cacheTtl: 0 },
        });
        if (r.ok || r.status === 206) {
          上游响应 = r;
          落地地址 = r.url || 地址;
          break;
        }
      } catch (e) {
      }
    }

    if (!上游响应) {
      return new Response('上游全部失败（可能该机房连不上 Google 视频 CDN）', { status: 502 });
    }
    let 已发 = 0;
    const 截断 = new TransformStream({
      transform(chunk, ctrl) {
        if (已发 >= 字节数) return;
        const 剩 = 字节数 - 已发;
        if (chunk.byteLength > 剩) {
          已发 = 字节数;
          ctrl.enqueue(chunk.slice(0, 剩));
        } else {
          已发 += chunk.byteLength;
          ctrl.enqueue(chunk);
        }
      },
    });

    let 落地主机 = 落地地址;
    try { 落地主机 = new URL(落地地址).host; } catch (e) { /* 保持原样 */ }

    return new Response(上游响应.body.pipeThrough(截断), {
      status: 200,
      headers: {
        'Content-Type': 'application/octet-stream',
        'Content-Length': String(字节数),
        'Cache-Control': 'no-store, no-cache, must-revalidate',
        'X-Speed-Bytes': String(字节数),
        'X-Upstream-Mode': 用静态 ? 'dl.google.com' : 'gvt1-video-cdn',
        'X-Upstream-Landed': 落地主机,
      },
    });
  }
}
// ====================== 测速端点结束 ======================
