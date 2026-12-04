/* AURUM IV — Master Productization 4-Tab Client Controller (Chat · Letters · Memory · Me) */
(function () {
  "use strict";

  let state = null;
  let activeTab = "chat";
  let memoryFilter = "all";
  let replyToMsgId = null;

  const $ = (id) => document.getElementById(id);

  function toast(msg) {
    const el = $("toast");
    if (!el) return;
    el.textContent = msg;
    el.classList.remove("hidden");
    clearTimeout(toast._t);
    toast._t = setTimeout(() => el.classList.add("hidden"), 3200);
  }

  async function apiGet(path) {
    const res = await fetch(path, { credentials: "same-origin" });
    const data = await res.json();
    if (!res.ok) throw new Error(data.message || data.error || "Request failed");
    return data;
  }

  async function apiPost(path, payload) {
    const res = await fetch(path, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload || {}),
      credentials: "same-origin",
    });
    const data = await res.json();
    if (!res.ok) throw new Error(data.message || data.error || "Request failed");
    return data;
  }

  function switchTab(tab) {
    if (!["chat", "letters", "memory", "me"].includes(tab)) return;
    activeTab = tab;
    document.querySelectorAll(".tab-btn").forEach((btn) => {
      const isAct = btn.dataset.tab === tab;
      btn.classList.toggle("active", isAct);
      btn.setAttribute("aria-selected", isAct ? "true" : "false");
    });
    document.querySelectorAll(".tab-panel").forEach((sec) => {
      sec.classList.toggle("active", sec.id === "tab-" + tab);
    });
  }

  function fmtTime(iso) {
    if (!iso) return "";
    try {
      const d = new Date(iso);
      return d.toLocaleString("zh-CN", { month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit" });
    } catch (_) {
      return String(iso).slice(0, 16);
    }
  }

  function renderChat() {
    const bound = Boolean(state && state.binding_status && state.binding_status.bound);
    const binding = bound ? state.binding_status.binding : null;
    $("unbound-welcome").classList.toggle("hidden", bound);
    $("chat-workspace").classList.toggle("hidden", !bound);
    if (!bound) {
      $("chat-peer-title").textContent = "唯一连接";
      $("chat-peer-sub").textContent = "尚未建立绑定 · 仅允许 1:1 私人连接";
      return;
    }
    $("chat-peer-title").textContent = binding.peer_display_name || binding.peer_vid;
    const dom = state.aurum_domain;
    $("chat-peer-sub").textContent = dom
      ? "端到端加密 · 专属域 " + dom.vos_private_uri
      : "端到端加密私人对话";

    const feed = $("chat-messages");
    feed.textContent = "";
    const query = ($("chat-search-input").value || "").trim().toLowerCase();
    const msgs = (state.messages || []).filter((m) => {
      if (!query) return true;
      const hay = ((m.text || "") + " " + (m.caption || "") + " " + ((m.attachment || {}).filename || "")).toLowerCase();
      return hay.includes(query);
    });

    if (!msgs.length) {
      const empty = document.createElement("p");
      empty.className = "muted";
      empty.textContent = query ? "没有匹配的本地消息。" : "还没有消息，发送第一句话开始你们的私人对话。";
      feed.appendChild(empty);
      return;
    }

    msgs.forEach((m) => {
      const row = document.createElement("div");
      row.className = "msg-row " + (m.direction === "out" ? "out" : "in");

      const bubble = document.createElement("div");
      bubble.className = "msg-bubble";

      if (m.quote_preview) {
        const q = document.createElement("div");
        q.className = "msg-quote";
        q.textContent = "回复：" + m.quote_preview;
        bubble.appendChild(q);
      }

      if (m.recalled) {
        const rec = document.createElement("em");
        rec.className = "muted";
        rec.textContent = "消息已撤回（提示：无法删除对方此前已保存或截图的内容）";
        bubble.appendChild(rec);
      } else if (m.attachment) {
        const link = document.createElement("a");
        link.href = "/api/attachment?msg_id=" + encodeURIComponent(m.msg_id);
        link.target = "_blank";
        link.rel = "noopener";
        link.textContent = "📎 " + (m.attachment.filename || "加密附件");
        link.style.color = "var(--gold)";
        bubble.appendChild(link);
        if (m.caption) {
          const cap = document.createElement("div");
          cap.textContent = m.caption;
          bubble.appendChild(cap);
        }
      } else {
        const txt = document.createElement("div");
        txt.textContent = m.text || "";
        bubble.appendChild(txt);
      }

      row.appendChild(bubble);

      const meta = document.createElement("div");
      meta.className = "msg-meta";
      const statusText = m.delivery_status === "read" ? "已读" : m.delivery_status === "delivered_to_peer" ? "对方设备已收到" : "已发送";
      meta.textContent = fmtTime(m.created_at) + (m.edited_at ? " · 已编辑" : "") + (m.favorited ? " · ★" : "") + (m.direction === "out" ? " · " + statusText : "");
      row.appendChild(meta);

      if (!m.recalled) {
        const actions = document.createElement("div");
        actions.className = "msg-actions";
        const btnReply = document.createElement("button");
        btnReply.textContent = "回复";
        btnReply.onclick = () => {
          replyToMsgId = m.msg_id;
          $("reply-preview-text").textContent = "回复：" + (m.text || m.caption || "附件").slice(0, 50);
          $("reply-bar").classList.remove("hidden");
          $("chat-input").focus();
        };
        actions.appendChild(btnReply);

        const btnFav = document.createElement("button");
        btnFav.textContent = m.favorited ? "取消收藏" : "收藏";
        btnFav.onclick = async () => {
          await apiPost("/api/messages/favorite", { msg_id: m.msg_id, favorited: !m.favorited });
          await refreshState();
        };
        actions.appendChild(btnFav);

        if (m.direction === "out" && m.kind === "text") {
          const btnEdit = document.createElement("button");
          btnEdit.textContent = "编辑";
          btnEdit.onclick = async () => {
            const next = window.prompt("编辑消息：", m.text || "");
            if (next && next.trim()) {
              await apiPost("/api/messages/edit", { msg_id: m.msg_id, text: next.trim() });
              await refreshState();
            }
          };
          actions.appendChild(btnEdit);

          const btnRecall = document.createElement("button");
          btnRecall.textContent = "撤回";
          btnRecall.onclick = async () => {
            if (!window.confirm("确认撤回此消息？（注意：无法删除对方此前已保存、复制或截图的内容）")) return;
            await apiPost("/api/messages/recall", { msg_id: m.msg_id });
            toast("已发送撤回请求");
            await refreshState();
          };
          actions.appendChild(btnRecall);
        }

        const btnDel = document.createElement("button");
        btnDel.textContent = "本地删除";
        btnDel.onclick = async () => {
          await apiPost("/api/messages/delete", { msg_id: m.msg_id });
          await refreshState();
        };
        actions.appendChild(btnDel);

        row.appendChild(actions);
      }

      feed.appendChild(row);
    });
    feed.scrollTop = feed.scrollHeight;
  }

  function renderLetters() {
    const dom = state && state.aurum_domain;
    $("letters-domain-line").textContent = dom
      ? "Powered by V-Mail Private · 你的私人地址：" + dom.my_vmail_address
      : "Powered by V-Mail Private · 完成唯一绑定后自动创建独立私人邮件域";

    const list = $("letters-list");
    list.textContent = "";
    const letters = (state && state.letters) || [];
    const capsules = (state && state.time_capsules) || [];

    if (!letters.length && !capsules.length) {
      const card = document.createElement("div");
      card.className = "card";
      card.innerHTML = "<p class='muted'>还没有私人书信。点击右上角「写一封信」，即可通过独立私人邮件域向唯一连接对象寄信或设定未来送达书信。</p>";
      list.appendChild(card);
      return;
    }

    letters.forEach((lt) => {
      const card = document.createElement("article");
      card.className = "card";
      const h = document.createElement("h3");
      h.textContent = lt.title || "无题书信";
      card.appendChild(h);

      const meta = document.createElement("p");
      meta.className = "muted";
      meta.textContent =
        (lt.sender_name || lt.sender_vid) +
        " · " +
        fmtTime(lt.sent_at || lt.created_at) +
        (lt.deliver_at ? " · 未来送达：" + fmtTime(lt.deliver_at) : "") +
        " · Powered by V-Mail Private";
      card.appendChild(meta);

      const body = document.createElement("p");
      body.style.whiteSpace = "pre-wrap";
      body.textContent = lt.locked_until_delivery
        ? "此未来书信将在 " + fmtTime(lt.deliver_at) + " 开启（定时投递，非密码学时间锁）。"
        : lt.body || "";
      card.appendChild(body);
      list.appendChild(card);
    });

    capsules.forEach((cap) => {
      const card = document.createElement("article");
      card.className = "card";
      const h = document.createElement("h3");
      h.textContent = "⏳ 未来书信 · " + (cap.title || "时间胶囊");
      card.appendChild(h);
      const body = document.createElement("p");
      body.textContent = cap.locked ? "预计开启时间：" + fmtTime(cap.unlock_at) : cap.message || "";
      card.appendChild(body);
      list.appendChild(card);
    });
  }

  function renderMemory() {
    const elig = state && state.liber_memoriae;
    if (elig) {
      $("book-status-title").textContent = elig.unlocked
        ? "已解锁 · 可生成实体纪念书（连续绑定满 " + elig.completed_natural_years + " 周年）"
        : "距离一周年解锁还差 " + elig.days_remaining_to_first_year + " 天";
      $("book-status-desc").textContent = elig.reason + "（个人数据导出永不受一年限制）";
    } else {
      $("book-status-title").textContent = "等待建立唯一连接";
      $("book-status-desc").textContent = "连续保持同一有效绑定关系满一个自然年后解锁一键纪念书生成与印刷排版。";
    }

    const list = $("memories-list");
    list.textContent = "";
    const query = ($("memory-search-input").value || "").trim().toLowerCase();
    const memories = ((state && state.memories) || []).filter((m) => {
      if (memoryFilter === "album" && m.memory_type !== "photo") return false;
      if (memoryFilter === "story" && m.memory_type !== "story") return false;
      if (memoryFilter === "starred" && !m.starred) return false;
      if (query) {
        const hay = ((m.title || "") + " " + (m.story || "")).toLowerCase();
        if (!hay.includes(query)) return false;
      }
      return true;
    });

    if (!memories.length) {
      const card = document.createElement("div");
      card.className = "card";
      card.innerHTML = "<p class='muted'>这里还没有共同回忆。点击右上角「发布回忆」，可以直接发布纯文字感想、长文故事或重要纪念日。</p>";
      list.appendChild(card);
      return;
    }

    memories.forEach((m) => {
      const card = document.createElement("article");
      card.className = "card";
      const top = document.createElement("div");
      top.className = "kv-row";
      const h = document.createElement("h3");
      h.style.margin = "0";
      h.textContent = m.title || "无题回忆";
      const starBtn = document.createElement("button");
      starBtn.className = "text-btn";
      starBtn.textContent = m.starred ? "★ 已收藏" : "☆ 收藏";
      starBtn.onclick = async () => {
        await apiPost("/api/constellation/toggle", { memory_id: m.memory_id, starred: !m.starred });
        await refreshState();
      };
      top.appendChild(h);
      top.appendChild(starBtn);
      card.appendChild(top);

      const meta = document.createElement("p");
      meta.className = "muted";
      meta.textContent = (m.sender_name || m.sender_vid) + " · " + (m.memory_date || fmtTime(m.created_at)) + " · " + m.memory_type;
      card.appendChild(meta);

      const body = document.createElement("p");
      body.style.whiteSpace = "pre-wrap";
      body.textContent = m.story || "";
      card.appendChild(body);
      list.appendChild(card);
    });
  }

  function renderMe() {
    if (!state) return;
    const id = state.identity || {};
    $("me-identity-line").textContent = (id.display_name || "用户") + " · " + (id.vid || "");

    const bs = state.binding_status || {};
    const bound = Boolean(bs.bound);
    const summary = $("me-binding-summary");
    summary.textContent = "";

    const addKv = (k, v) => {
      const row = document.createElement("div");
      row.className = "kv-row";
      const s1 = document.createElement("span");
      s1.textContent = k;
      const s2 = document.createElement("span");
      s2.textContent = v;
      row.appendChild(s1);
      row.appendChild(s2);
      summary.appendChild(row);
    };

    if (bound && bs.binding) {
      addKv("绑定状态", "已建立唯一连接");
      addKv("连接对象", bs.binding.peer_display_name || bs.binding.peer_vid);
      if (state.aurum_domain) {
        addKv("VOS 私有域", state.aurum_domain.vos_private_uri);
        addKv("私人书信地址", state.aurum_domain.my_vmail_address);
        addKv("公网域名状态", state.aurum_domain.public_dns_deployed ? state.aurum_domain.public_subdomain_preview : "本地私有模式（未部署公网 DNS）");
      }
    } else {
      addKv("绑定状态", "未绑定");
      addKv("规则", "同一时间仅允许 1 位有效连接对象");
    }

    $("me-bind-controls").classList.toggle("hidden", bound);
    $("me-unbind-box").classList.toggle("hidden", !bound);

    // Pending creator confirmation
    const pendBox = $("pending-confirm-box");
    pendBox.textContent = "";
    const pending = (bs.pending_invites || []).filter((inv) => inv.status === "pending_creator_confirm");
    pendBox.classList.toggle("hidden", !pending.length);
    pending.forEach((inv) => {
      const btn = document.createElement("button");
      btn.className = "gold-btn";
      btn.textContent = "双方确认绑定：" + (inv.invitee_vid || inv.invite_id);
      btn.onclick = async () => {
        await apiPost("/api/binding/confirm", { invite_id: inv.invite_id, expected_invitee_vid: inv.invitee_vid });
        toast("唯一连接已正式建立");
        await refreshState();
        switchTab("chat");
      };
      pendBox.appendChild(btn);
    });

    // Safety number
    const sn = state.safety_number;
    const snBox = $("me-safety-box");
    const btnVerify = $("btn-verify-safety");
    if (sn && sn.digits) {
      snBox.textContent = "安全号码：" + sn.digits + (sn.verified ? "（已验证）" : "（待核对）");
      btnVerify.classList.toggle("hidden", Boolean(sn.verified));
    } else {
      snBox.textContent = "建立绑定后显示双方安全号码。";
      btnVerify.classList.add("hidden");
    }

    // Devices
    const devList = $("me-devices-list");
    devList.textContent = "";
    (state.devices || []).forEach((d) => {
      const row = document.createElement("div");
      row.className = "kv-row";
      const lbl = document.createElement("span");
      lbl.textContent = (d.device_label || d.device_id) + " (" + d.status + ")";
      row.appendChild(lbl);
      if (d.status === "active" && d.device_id !== id.device_id) {
        const rev = document.createElement("button");
        rev.className = "text-btn";
        rev.textContent = "撤销设备";
        rev.onclick = async () => {
          await apiPost("/api/devices/revoke", { target_device_id: d.device_id });
          toast("设备已撤销");
          await refreshState();
        };
        row.appendChild(rev);
      }
      devList.appendChild(row);
    });

    // Prefs
    const prefs = state.quiet_prefs || {};
    $("pref-quiet-mode").checked = Boolean(prefs.quiet_mode);
    $("pref-read-receipts").checked = Boolean(prefs.read_receipts_enabled);
    $("pref-high-contrast").checked = Boolean(prefs.high_contrast);
    document.documentElement.dataset.mode = prefs.mode === "light" ? "light" : "dark";
    document.documentElement.dataset.contrast = prefs.high_contrast ? "high" : "normal";

    // Advanced diagnostics (only inside collapsed <details>)
    $("diag-json").textContent = JSON.stringify(
      {
        version: state.app && state.app.version,
        security_posture: state.app && state.app.security_posture,
        sdk_status: state.sdk_status,
      },
      null,
      2
    );
  }

  function renderAll() {
    const alerts = (state && state.security_alerts) || [];
    const unack = alerts.filter((a) => !a.acknowledged && (a.severity === "critical" || a.severity === "high" || a.severity === "warning"));
    const banner = $("alert-banner");
    if (unack.length) {
      const a = unack[0];
      const msg =
        typeof a.detail === "string"
          ? a.detail
          : (a.detail && (a.detail.message || a.detail.reason || a.detail.code)) || a.alert_type || a.type || "检测到安全事件";
      banner.textContent = "安全提示：" + msg;
      banner.classList.remove("hidden");
    } else {
      banner.classList.add("hidden");
    }
    renderChat();
    renderLetters();
    renderMemory();
    renderMe();
  }

  async function refreshState() {
    try {
      state = await apiGet("/api/state");
      renderAll();
    } catch (err) {
      toast("同步失败：" + err.message);
    }
  }

  function wireEvents() {
    document.querySelectorAll(".tab-btn").forEach((btn) => {
      btn.addEventListener("click", () => switchTab(btn.dataset.tab));
    });

    // Keyboard shortcuts: Cmd/Ctrl + 1..4
    window.addEventListener("keydown", (e) => {
      if ((e.metaKey || e.ctrlKey) && ["1", "2", "3", "4"].includes(e.key)) {
        e.preventDefault();
        switchTab(["chat", "letters", "memory", "me"][Number(e.key) - 1]);
      }
    });

    $("btn-goto-bind").addEventListener("click", () => switchTab("me"));
    $("btn-sync").addEventListener("click", async () => {
      await refreshState();
      toast("已同步");
    });

    $("btn-theme-toggle").addEventListener("click", async () => {
      const nextMode = document.documentElement.dataset.mode === "light" ? "dark" : "light";
      document.documentElement.dataset.mode = nextMode;
      try {
        await apiPost("/api/prefs", { mode: nextMode });
      } catch (_) {}
    });

    $("chat-search-input").addEventListener("input", renderChat);
    $("memory-search-input").addEventListener("input", renderMemory);

    $("btn-cancel-reply").addEventListener("click", () => {
      replyToMsgId = null;
      $("reply-bar").classList.add("hidden");
    });

    $("chat-compose-form").addEventListener("submit", async (e) => {
      e.preventDefault();
      const input = $("chat-input");
      const text = input.value.trim();
      if (!text) return;
      try {
        await apiPost("/api/messages/text", { text, reply_to: replyToMsgId });
        input.value = "";
        replyToMsgId = null;
        $("reply-bar").classList.add("hidden");
        await refreshState();
      } catch (err) {
        toast("发送失败：" + err.message);
      }
    });

    $("chat-file-input").addEventListener("change", async (e) => {
      const file = e.target.files && e.target.files[0];
      if (!file) return;
      const reader = new FileReader();
      reader.onload = async () => {
        try {
          const b64 = String(reader.result).split(",")[1] || "";
          const kind = file.type.startsWith("image/") ? "image" : file.type.startsWith("video/") ? "video" : file.type.startsWith("audio/") ? "voice" : "file";
          await apiPost("/api/messages/attachment", {
            filename: file.name,
            mime_type: file.type || "application/octet-stream",
            kind,
            data_b64: b64,
          });
          toast("加密附件已发送");
          await refreshState();
        } catch (err) {
          toast("附件发送失败：" + err.message);
        }
      };
      reader.readAsDataURL(file);
      e.target.value = "";
    });

    // Letters
    $("btn-open-letter-composer").addEventListener("click", () => $("letter-composer").classList.toggle("hidden"));
    $("btn-cancel-letter").addEventListener("click", () => $("letter-composer").classList.add("hidden"));
    $("btn-send-letter").addEventListener("click", async () => {
      try {
        const dtVal = $("letter-deliver-at").value;
        await apiPost("/api/letters", {
          title: $("letter-title").value,
          body: $("letter-body").value,
          stationery: $("letter-stationery").value,
          deliver_at: dtVal ? new Date(dtVal).toISOString() : null,
        });
        $("letter-title").value = "";
        $("letter-body").value = "";
        $("letter-deliver-at").value = "";
        $("letter-composer").classList.add("hidden");
        toast("私人书信已通过 V-Mail Private 加密寄出");
        await refreshState();
      } catch (err) {
        toast("寄信失败：" + err.message);
      }
    });

    // Memory
    document.querySelectorAll(".chip").forEach((ch) => {
      ch.addEventListener("click", () => {
        memoryFilter = ch.dataset.mfilter;
        document.querySelectorAll(".chip").forEach((c) => c.classList.toggle("active", c === ch));
        renderMemory();
      });
    });
    $("btn-open-memory-composer").addEventListener("click", () => $("memory-composer").classList.toggle("hidden"));
    $("btn-cancel-memory").addEventListener("click", () => $("memory-composer").classList.add("hidden"));
    $("btn-publish-memory").addEventListener("click", async () => {
      try {
        await apiPost("/api/memories", {
          title: $("memory-title").value,
          story: $("memory-story").value,
          memory_type: $("memory-type").value,
          memory_date: $("memory-date").value || null,
          starred: false,
        });
        $("memory-title").value = "";
        $("memory-story").value = "";
        $("memory-composer").classList.add("hidden");
        toast("已发布至 Memory");
        await refreshState();
      } catch (err) {
        toast("发布失败：" + err.message);
      }
    });
    $("btn-export-personal").addEventListener("click", async () => {
      try {
        const data = await apiPost("/api/export/personal", {});
        const blob = new Blob([JSON.stringify(data, null, 2)], { type: "application/json" });
        const url = URL.createObjectURL(blob);
        const a = document.createElement("a");
        a.href = url;
        a.download = "aurum-iv-personal-export.json";
        a.click();
        URL.revokeObjectURL(url);
        toast("已导出个人数据（不受一年限制）");
      } catch (err) {
        toast("导出失败：" + err.message);
      }
    });

    // Me — binding, safety, prefs, backup
    $("btn-create-invite").addEventListener("click", async () => {
      try {
        const inv = await apiPost("/api/binding/invite", { ttl_hours: 24 });
        const box = $("invite-output");
        box.textContent = "邀请码：" + inv.invite_code + "  |  一次性令牌：" + inv.invite_token;
        box.classList.remove("hidden");
        toast("已生成一次性绑定邀请");
        await refreshState();
      } catch (err) {
        toast("生成邀请失败：" + err.message);
      }
    });
    $("btn-accept-invite").addEventListener("click", async () => {
      try {
        await apiPost("/api/binding/accept", {
          invite_code: $("accept-code").value.trim(),
          invite_token: $("accept-token").value.trim(),
        });
        toast("已接受邀请，等待发起方最终确认");
        await refreshState();
      } catch (err) {
        toast("接受邀请失败：" + err.message);
      }
    });
    $("btn-unbind").addEventListener("click", async () => {
      if (!window.confirm("确认单方解除当前绑定？解除后将立即停止新消息、撤销专属域名并取消未送达的未来书信。")) return;
      try {
        await apiPost("/api/binding/unbind", {});
        toast("已安全解除绑定");
        await refreshState();
      } catch (err) {
        toast("解绑失败：" + err.message);
      }
    });
    $("btn-verify-safety").addEventListener("click", async () => {
      await apiPost("/api/security/verify", {});
      toast("已标记安全号码已核对");
      await refreshState();
    });
    const savePrefs = async () => {
      await apiPost("/api/prefs", {
        quiet_mode: $("pref-quiet-mode").checked,
        read_receipts_enabled: $("pref-read-receipts").checked,
        high_contrast: $("pref-high-contrast").checked,
      });
      await refreshState();
    };
    $("pref-quiet-mode").addEventListener("change", savePrefs);
    $("pref-read-receipts").addEventListener("change", savePrefs);
    $("pref-high-contrast").addEventListener("change", savePrefs);
    $("btn-export-backup").addEventListener("click", async () => {
      const pw = $("backup-passphrase").value;
      if (!pw || pw.length < 8) {
        toast("请设置至少 8 位备份密码");
        return;
      }
      try {
        const res = await apiPost("/api/backup/export", { passphrase: pw });
        toast("已生成加密备份（" + res.bytes + " 字节）");
      } catch (err) {
        toast("备份失败：" + err.message);
      }
    });
  }

  wireEvents();
  refreshState();
})();
