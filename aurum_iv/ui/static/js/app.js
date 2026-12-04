(() => {
  "use strict";
  const $ = (s) => document.querySelector(s);
  const $$ = (s) => Array.from(document.querySelectorAll(s));
  const esc = (t) => String(t ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  let state = null;
  let replyTo = null;
  let searchActive = false;

  async function api(path, body) {
    const opt = body === undefined ? {} : { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) };
    const r = await fetch(path, opt);
    const j = await r.json().catch(() => ({}));
    if (!r.ok) throw new Error(j.message || j.error || r.statusText);
    return j;
  }
  const toast = (m) => { const b = $("#alertBanner"); b.textContent = m; b.dataset.toast = "1"; b.dataset.alertId = ""; b.classList.remove("hidden"); clearTimeout(toast._t); toast._t = setTimeout(() => { delete b.dataset.toast; b.classList.add("hidden"); }, 6000); };
  $("#alertBanner").addEventListener("click", () => {
    const b = $("#alertBanner"), id = b.dataset.alertId;
    if (id) { const d = JSON.parse(localStorage.getItem("aurum.dismissedAlerts") || "[]"); d.push(id); localStorage.setItem("aurum.dismissedAlerts", JSON.stringify(d.slice(-200))); }
    delete b.dataset.toast; b.classList.add("hidden");
  });

  function applyTheme(prefs) {
    const root = document.documentElement;
    const th = (state && state.themes && state.themes[prefs.theme]) || null;
    root.dataset.theme = prefs.theme; root.dataset.mode = prefs.mode;
    root.dataset.reducedMotion = prefs.reduced_motion ? "1" : "0";
    root.dataset.contrast = prefs.high_contrast ? "1" : "0";
    if (!th) return;
    const t = th[prefs.mode];
    const map = { bg: "bg", bg2: "bg2", surface: "surface", surface2: "surface2", border: "border", fg: "fg", muted: "muted", gold: "gold", gold_bright: "gold-bright", accent: "accent", glow: "glow" };
    Object.entries(map).forEach(([k, v]) => root.style.setProperty("--" + v, t[k]));
  }

  function render() {
    if (!state) return;
    const s = state, prefs = s.quiet_prefs;
    applyTheme(prefs);
    $("#selfName").textContent = s.identity.display_name;
    $("#selfVid").textContent = s.identity.vid;
    $("#runtimeNotice").textContent = `${s.app.version} · ${s.app.security_posture.runtime}`;
    const b = s.binding_status, bound = !!(b && b.bound);
    const badge = $("#bindingBadge");
    badge.textContent = bound ? "唯一连接已建立" : "未绑定"; badge.classList.toggle("bound", bound);
    const chip = $("#e2eChip");
    if (bound) {
      const v = s.safety_number && s.safety_number.verified;
      chip.textContent = v ? "端到端加密 · 已核验" : "端到端加密 · 待核验安全号码";
      chip.className = "e2e-chip " + (v ? "ok" : "warn");
      $("#peerHeader").textContent = b.binding.peer_display_name || "唯一连接";
      $("#peerSubtitle").textContent = "Among billions, one connection.";
    } else {
      chip.textContent = "未建立连接"; chip.className = "e2e-chip";
      $("#peerHeader").textContent = "AURUM IV"; $("#peerSubtitle").textContent = "亿万人海，唯一连接。";
    }
    // Only security-significant events surface as a banner; routine binding events stay silent (Quiet Space).
    const LABELS = {
      peer_key_or_device_changed: "对方的身份密钥或授权设备发生变化。请重新核验安全号码。",
      relationship_unbound: "唯一连接已解除，后续通信与共享空间访问已立即撤销。",
      envelope_rejected: "一条未通过完整性/重放校验的密文已被拒收。",
    };
    const dismissed = JSON.parse(localStorage.getItem("aurum.dismissedAlerts") || "[]");
    const sig = (s.security_alerts || []).filter((a) => !a.acknowledged && LABELS[a.type] && !dismissed.includes(a.alert_id));
    const bn = $("#alertBanner");
    if (sig.length) {
      const a = sig[0];
      bn.textContent = "安全提醒：" + LABELS[a.type] + "（点击此处确认并关闭）";
      bn.style.cursor = "pointer"; bn.dataset.alertId = a.alert_id; bn.classList.remove("hidden");
    } else if (!bn.dataset.toast) bn.classList.add("hidden");
    renderMessages(s.messages); renderLetters(); renderMemories(); renderConstellation(); renderCapsules();
    renderSecurity(); renderQuiet();
  }

  function renderMessages(list) {
    const f = $("#messagesFeed");
    if (!list.length) { f.innerHTML = `<div class="empty-state">${state.binding_status.bound ? "尚无消息。此处只属于你们两人。" : "请先在「唯一连接与安全」中建立绑定。"}</div>`; return; }
    const byId = Object.fromEntries(list.map((m) => [m.msg_id, m]));
    f.innerHTML = list.map((m) => {
      const q = m.reply_to && byId[m.reply_to] ? `<div class="quote">${esc((byId[m.reply_to].text || byId[m.reply_to].caption || "[附件]").slice(0, 80))}</div>` : "";
      let body = "";
      if (m.kind === "attachment" && m.attachment) {
        const a = m.attachment;
        body = a.mime_type && a.mime_type.startsWith("image/") ? `<img class="att-img" src="/api/attachment?msg_id=${encodeURIComponent(m.msg_id)}" alt="">` : "";
        body += `<div>📎 ${esc(a.filename)} <span class="muted">(${a.size_bytes} B · ${esc(a.kind)})</span></div>`;
        if (m.caption) body += `<div>${esc(m.caption)}</div>`;
      } else body = esc(m.text);
      const st = { delivered_to_relay: "已送达中继", delivered_to_peer: "已送达对方", read: "已读" }[m.delivery_status] || m.delivery_status;
      return `<div class="bubble ${m.direction}" data-id="${esc(m.msg_id)}">${q}${body}<div class="meta"><span>${esc((m.created_at || "").replace("T", " ").replace("Z", ""))}</span>${m.direction === "out" ? `<span>${st}</span>` : `<span class="reply-link" data-reply="${esc(m.msg_id)}">回复</span>`}</div></div>`;
    }).join("");
    f.scrollTop = f.scrollHeight;
    $$("[data-reply]").forEach((el) => el.onclick = () => { replyTo = el.dataset.reply; const m = byId[replyTo]; $("#replyPreview").innerHTML = `<span>回复：${esc((m.text || m.caption || "[附件]").slice(0, 60))}</span><span style="cursor:pointer" id="cancelReply">✕</span>`; $("#replyPreview").classList.remove("hidden"); $("#cancelReply").onclick = clearReply; $("#msgInput").focus(); });
    if (state.quiet_prefs.read_receipts_enabled) list.filter((m) => m.direction === "in" && m.delivery_status !== "read_sent" && !renderMessages._r?.has(m.msg_id)).slice(-3).forEach((m) => { (renderMessages._r ||= new Set()).add(m.msg_id); api("/api/messages/read", { msg_id: m.msg_id }).catch(() => {}); });
  }
  function clearReply() { replyTo = null; $("#replyPreview").classList.add("hidden"); }

  function renderLetters() {
    const L = state.letters, el = $("#lettersList");
    el.innerHTML = L.length ? L.map((l) => `<div class="item-card ${esc(l.stationery)} ${l.locked_until_delivery ? "locked" : ""}"><div class="t">${esc(l.title)}</div><div class="m">${esc(l.sender_name)} · ${esc((l.sent_at || "").slice(0, 10))}${l.deliver_at ? " · 显现于 " + esc(l.deliver_at) : ""}</div>${l.locked_until_delivery ? "<div class='muted'>此信尚未到显现时间（客户端定时隐藏）</div>" : `<div style="white-space:pre-wrap">${esc(l.body)}</div>${l.handwriting_svg ? `<img class="hand-svg" src="data:image/svg+xml;utf8,${encodeURIComponent(l.handwriting_svg)}">` : ""}`}</div>`).join("") : `<div class="empty-state">书信匣为空</div>`;
  }
  function renderMemories() {
    const M = state.memories, el = $("#memoriesList");
    el.innerHTML = M.length ? M.map((m) => `<div class="item-card"><div class="t">${esc(m.title)}</div><div class="m">${esc(m.memory_date)} · ${esc(m.memory_type)} · ${esc(m.sender_name)}</div><div style="white-space:pre-wrap">${esc(m.story)}</div><div style="margin-top:8px"><label class="check-row"><input type="checkbox" data-star="${esc(m.memory_id)}" ${m.starred ? "checked" : ""}><span>点亮于双星星座</span></label></div></div>`).join("") : `<div class="empty-state">纪念馆尚无条目</div>`;
    $$("[data-star]").forEach((c) => c.onchange = async () => { try { await api("/api/constellation/toggle", { memory_id: c.dataset.star, starred: c.checked }); await refresh(); } catch (e) { toast(e.message); } });
  }
  function renderConstellation() {
    const c = state.constellation, st = $("#constellationCanvas");
    if (!c || !c.bound) { st.innerHTML = `<div class="empty-state">建立唯一绑定后生成专属双星标识</div>`; $("#constellationCode").textContent = "—"; $("#constellationLegend").innerHTML = ""; return; }
    $("#constellationCode").textContent = c.catalog_code;
    const [a, b] = c.primary_stars, ang = c.orbit_angle_deg;
    const star = (x, y, r, col) => `<path d="M${x} ${y - r} L${x + r * .28} ${y - r * .28} L${x + r} ${y} L${x + r * .28} ${y + r * .28} L${x} ${y + r} L${x - r * .28} ${y + r * .28} L${x - r} ${y} L${x - r * .28} ${y - r * .28} Z" fill="${col}"/>`;
    const mem = c.memory_stars.map((s) => `<g><circle cx="${s.x}" cy="${s.y}" r="${s.magnitude * 1.6}" fill="#E2C78E" opacity=".85"><title>${esc(s.title)} · ${esc(s.memory_date)}</title></circle><circle cx="${s.x}" cy="${s.y}" r="${s.magnitude * 3.4}" fill="none" stroke="#C9A86A" stroke-opacity=".18"/></g>`).join("");
    st.innerHTML = `<svg viewBox="0 0 440 280" role="img" aria-label="Constellation"><g transform="rotate(${ang - 90} 220 140)"><ellipse cx="220" cy="140" rx="${c.binary_separation}" ry="${c.binary_separation * .46}" fill="none" stroke="#C9A86A" stroke-opacity=".35" stroke-dasharray="3 5"/></g>${mem}${star(a.x, a.y, 12, "#C9A86A")}${star(b.x, b.y, 12, "#E2C78E")}<text x="${a.x}" y="${a.y + 28}" fill="#B6AFA1" font-size="11" text-anchor="middle">${esc(a.label)}</text><text x="${b.x}" y="${b.y + 28}" fill="#B6AFA1" font-size="11" text-anchor="middle">${esc(b.label)}</text></svg>`;
    $("#constellationLegend").innerHTML = `<span>已点亮回忆 ${c.memory_stars.length}</span><span>轨道角 ${c.orbit_angle_deg}°</span><span>仅显示双方主动选择保存的回忆</span>`;
  }
  function renderCapsules() {
    const C = state.time_capsules, el = $("#capsulesList");
    el.innerHTML = C.length ? C.map((c) => `<div class="item-card ${c.unlocked ? "" : "locked"}"><div class="t">${esc(c.title)}</div><div class="m">开启于 ${esc(c.unlock_at)} · ${esc(c.lock_mode)}</div>${c.unlocked ? `<div style="white-space:pre-wrap">${esc(c.message)}</div>` : "<div class='muted'>尚未到开启时间（客户端定时隐藏，非密码学时间锁）</div>"}</div>`).join("") : `<div class="empty-state">尚无胶囊</div>`;
  }
  function renderSecurity() {
    const s = state, b = s.binding_status, ctr = $("#bindingControls");
    let h = "";
    if (b.bound) {
      h += `<div class="item-card"><div class="t">${esc(b.binding.peer_display_name)}</div><div class="mono muted">${esc(b.binding.peer_vid)}</div><div class="m">关系标识 ${esc(b.binding.relationship_id)} · 建立于 ${esc(b.binding.bound_at)}</div></div><button class="btn danger" id="unbindBtn">单方解除绑定（立即撤销通信与共享空间访问）</button>`;
    } else {
      h += `<button class="btn gold" id="mkInviteBtn">生成一次性邀请</button><div id="inviteOut" class="stack"></div><hr class="sep"><div class="stack"><input type="text" id="accCode" placeholder="邀请码 AURUM-XXXX-XXXX"><input type="text" id="accToken" placeholder="邀请令牌"><button class="btn" id="acceptBtn">接受邀请（受邀方主动确认）</button></div>`;
      const pend = (b.pending_invitations || []).filter((i) => i.creator_vid === s.identity.vid && i.status === "pending_creator_confirm");
      pend.forEach((i) => { h += `<div class="item-card"><div class="m">受邀方已接受，等待你最终确认</div><div class="mono">${esc(i.invitee_vid)}</div><button class="btn gold sm" data-confirm="${esc(i.invite_id)}" data-invitee="${esc(i.invitee_vid)}">核验后确认绑定</button></div>`; });
    }
    ctr.innerHTML = h;
    const un = $("#unbindBtn"); if (un) un.onclick = async () => { if (confirm("确认单方解除绑定？此操作立即生效，旧数据不会迁移到新关系。")) { try { await api("/api/binding/unbind", {}); await refresh(); } catch (e) { toast(e.message); } } };
    const mk = $("#mkInviteBtn"); if (mk) mk.onclick = async () => { try { const i = await api("/api/binding/invite", { ttl_hours: 24 }); $("#inviteOut").innerHTML = `<div class="item-card"><div class="mono">码：${esc(i.invite_code)}</div><div class="mono" style="word-break:break-all">令牌：${esc(i.invite_token)}</div><div class="mono" style="word-break:break-all">${esc(i.invite_link)}</div><div class="sn-qr">${i.qr_svg}</div></div>`; } catch (e) { toast(e.message); } };
    const ac = $("#acceptBtn"); if (ac) ac.onclick = async () => { try { await api("/api/binding/accept", { invite_code: $("#accCode").value.trim(), invite_token: $("#accToken").value.trim() }); toast("已接受，等待对方最终确认"); await refresh(); } catch (e) { toast(e.message); } };
    $$("[data-confirm]").forEach((x) => x.onclick = async () => { try { await api("/api/binding/confirm", { invite_id: x.dataset.confirm, expected_invitee_vid: x.dataset.invitee }); await refresh(); } catch (e) { toast(e.message); } });

    const sp = $("#safetyPanel");
    if (s.safety_number) {
      const n = s.safety_number;
      sp.innerHTML = `<div class="sn-grid">${esc(n.rows).replace(/\n/g, "<br>")}</div><div class="row"><div class="sn-qr">${n.qr_svg}</div><div class="stack"><span class="badge ${n.verified ? "ok" : ""}">${n.verified ? "已核验" : "尚未核验"}</span><span class="muted sm-text">请与对方通过线下或语音比对以上 60 位数字；一致后点击确认。对方密钥或设备变更会自动重置核验状态。</span><button class="btn" id="verifyBtn">我已与对方核验一致</button></div></div>`;
      $("#verifyBtn").onclick = async () => { try { await api("/api/security/verify", {}); await refresh(); } catch (e) { toast(e.message); } };
    } else sp.innerHTML = `<div class="muted">建立绑定后可生成安全号码</div>`;

    $("#devicesList").innerHTML = (s.devices || []).map((d) => `<div class="device-row"><div><div>${esc(d.device_label)} ${d.device_id === s.identity.device_id ? "<span class='badge ok'>本机</span>" : ""}</div><div class="mono muted">${esc(d.device_id)}</div></div><div>${d.status === "active" ? `<span class="badge ok">active</span>` : `<span class="badge bad">revoked</span>`} ${d.status === "active" && d.device_id !== s.identity.device_id ? `<button class="btn danger sm" data-revoke="${esc(d.device_id)}">撤销</button>` : ""}</div></div>`).join("");
    $$("[data-revoke]").forEach((x) => x.onclick = async () => { if (confirm("撤销该设备？它将立即无法收发。")) { try { await api("/api/devices/revoke", { target_device_id: x.dataset.revoke }); await refresh(); } catch (e) { toast(e.message); } } });

    const p = s.app.security_posture;
    $("#postureList").innerHTML = [
      ["ok", "服务器不持有任何解密密钥，只存密文信封与密文附件"],
      ["ok", "Signal X3DH + Double Ratchet，前向保密与密钥轮换，AES-256-GCM 绑定完整头部与关系标识"],
      ["no", "服务器仍可观察：V-ID、设备、绑定对与时间、消息时间戳与密文大小、网络来源与轮询时机"],
      ["no", `运行时：${esc(p.runtime)}（非 Veltrix Native 裸机版）`],
      ["no", `hardware_hsm=${p.hardware_hsm} · independent_audit=${esc(p.independent_audit)} · production_clearance=${p.production_clearance}`],
      ["no", "唯一绑定以 V-ID 为单位，无法阻止同一个人注册多个账号"],
      ["no", `时间胶囊：${esc(p.time_capsule_mode)}，不是密码学时间锁`],
      ["no", "未经独立安全审计，不宣称绝对安全"],
    ].map(([c, t]) => `<li class="${c}">${t}</li>`).join("");
  }
  function renderQuiet() {
    const p = state.quiet_prefs;
    $("#prefReadReceipts").checked = p.read_receipts_enabled; $("#prefPresence").checked = p.presence_opt_in; $("#prefQuietMode").checked = p.quiet_mode;
    $("#prefReducedMotion").checked = p.reduced_motion; $("#prefHighContrast").checked = p.high_contrast;
    $("#themeGrid").innerHTML = Object.values(state.themes).map((t) => { const c = t[p.mode]; return `<div class="theme-tile ${t.id === p.theme ? "active" : ""}" data-theme="${t.id}"><div class="sw"><span style="background:${c.bg}"></span><span style="background:${c.gold}"></span><span style="background:${c.fg}"></span></div><div>${esc(t.name)}</div></div>`; }).join("");
    $$(".theme-tile").forEach((x) => x.onclick = () => savePrefs({ theme: x.dataset.theme }));
  }
  async function savePrefs(u) { try { await api("/api/prefs", u); await refresh(); } catch (e) { toast(e.message); } }

  async function refresh() { try { state = await api("/api/state"); render(); } catch (e) { toast(e.message); } }

  $$(".nav-btn").forEach((b) => b.onclick = () => { $$(".nav-btn").forEach((x) => x.classList.remove("active")); b.classList.add("active"); $$(".panel").forEach((p) => p.classList.remove("active")); $("#tab-" + b.dataset.tab).classList.add("active"); });
  $("#syncNowBtn").onclick = refresh;
  $("#msgForm").onsubmit = async (e) => { e.preventDefault(); const t = $("#msgInput").value.trim(); if (!t) return; try { await api("/api/messages/text", { text: t, reply_to: replyTo }); $("#msgInput").value = ""; clearReply(); await refresh(); } catch (x) { toast(x.message); } };
  $("#attFileInput").onchange = async (e) => {
    const f = e.target.files[0]; if (!f) return; if (f.size > 10 * 1024 * 1024) { toast("附件上限 10 MiB"); return; }
    const buf = new Uint8Array(await f.arrayBuffer()); let bin = ""; for (let i = 0; i < buf.length; i += 0x8000) bin += String.fromCharCode.apply(null, buf.subarray(i, i + 0x8000));
    const kind = f.type.startsWith("image/") ? "image" : f.type.startsWith("audio/") ? "voice" : "file";
    try { await api("/api/messages/attachment", { data_b64: btoa(bin), filename: f.name, mime_type: f.type || "application/octet-stream", kind, reply_to: replyTo }); clearReply(); await refresh(); } catch (x) { toast(x.message); } e.target.value = "";
  };
  $("#localSearchBtn").onclick = async () => { const q = $("#localSearchInput").value.trim(); if (!q) return; try { const r = await api("/api/search?q=" + encodeURIComponent(q)); searchActive = true; $("#clearSearchBtn").classList.remove("hidden"); renderMessages(r.results); } catch (x) { toast(x.message); } };
  $("#clearSearchBtn").onclick = () => { searchActive = false; $("#clearSearchBtn").classList.add("hidden"); $("#localSearchInput").value = ""; renderMessages(state.messages); };

  const cv = $("#handwritingCanvas"), cx = cv.getContext("2d"); let drawing = false, strokes = [], cur = [];
  cx.lineWidth = 2; cx.lineCap = "round"; cx.strokeStyle = "#181715";
  const pos = (e) => { const r = cv.getBoundingClientRect(); return [(e.clientX - r.left) * cv.width / r.width, (e.clientY - r.top) * cv.height / r.height]; };
  cv.onpointerdown = (e) => { drawing = true; cur = [pos(e)]; cx.beginPath(); cx.moveTo(...cur[0]); };
  cv.onpointermove = (e) => { if (!drawing) return; const p = pos(e); cur.push(p); cx.lineTo(...p); cx.stroke(); };
  window.addEventListener("pointerup", () => { if (drawing) { drawing = false; if (cur.length > 1) strokes.push(cur); cur = []; } });
  $("#clearCanvasBtn").onclick = () => { cx.clearRect(0, 0, cv.width, cv.height); strokes = []; };
  const strokesToSvg = () => strokes.length ? `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 ${cv.width} ${cv.height}" width="${cv.width}" height="${cv.height}"><rect width="100%" height="100%" fill="#F5F1E8"/>${strokes.map((s) => `<polyline fill="none" stroke="#181715" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" points="${s.map((p) => p.map((n) => n.toFixed(1)).join(",")).join(" ")}"/>`).join("")}</svg>` : null;

  $("#letterForm").onsubmit = async (e) => { e.preventDefault(); try { await api("/api/letters", { title: $("#letterTitle").value, body: $("#letterBody").value, stationery: $("#letterStationery").value, deliver_at: $("#letterDeliverAt").value.trim() || null, handwriting_svg: strokesToSvg() }); e.target.reset(); $("#clearCanvasBtn").click(); await refresh(); } catch (x) { toast(x.message); } };
  $("#memoryForm").onsubmit = async (e) => { e.preventDefault(); try { await api("/api/memories", { title: $("#memoryTitle").value, story: $("#memoryStory").value, memory_type: $("#memoryType").value, memory_date: $("#memoryDate").value || null, starred: $("#memoryStarred").checked }); e.target.reset(); await refresh(); } catch (x) { toast(x.message); } };
  $("#capsuleForm").onsubmit = async (e) => { e.preventDefault(); try { await api("/api/capsules", { title: $("#capsuleTitle").value, message: $("#capsuleMsg").value, unlock_at: $("#capsuleUnlockAt").value.trim() }); e.target.reset(); await refresh(); } catch (x) { toast(x.message); } };
  $("#prefReadReceipts").onchange = (e) => savePrefs({ read_receipts_enabled: e.target.checked });
  $("#prefPresence").onchange = (e) => savePrefs({ presence_opt_in: e.target.checked });
  $("#prefQuietMode").onchange = (e) => savePrefs({ quiet_mode: e.target.checked });
  $("#prefReducedMotion").onchange = (e) => savePrefs({ reduced_motion: e.target.checked });
  $("#prefHighContrast").onchange = (e) => savePrefs({ high_contrast: e.target.checked });
  $("#modeDarkBtn").onclick = () => savePrefs({ mode: "dark" });
  $("#modeLightBtn").onclick = () => savePrefs({ mode: "light" });
  $("#exportBackupBtn").onclick = async () => {
    const pw = $("#backupPass").value; if (pw.length < 8) { toast("备份口令至少 8 位"); return; }
    try { const r = await api("/api/backup/export", { passphrase: pw }); const blob = new Blob([Uint8Array.from(atob(r.bundle_b64), (c) => c.charCodeAt(0))], { type: "application/octet-stream" }); const a = document.createElement("a"); a.href = URL.createObjectURL(blob); a.download = "aurum-iv-backup.aivbak"; a.click(); $("#backupStatus").textContent = `已导出 ${r.bytes} 字节（Scrypt + AES-256-GCM）`; $("#backupPass").value = ""; } catch (x) { toast(x.message); }
  };

  refresh();
  // Quiet by design: slow, visible-tab-only polling; no push notifications, no badges.
  setInterval(() => { if (!document.hidden && !searchActive) refresh(); }, 8000);
})();
