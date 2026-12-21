//! Same-owner history sync. Live accounts, queues and private sessions stay on their device.
use super::*;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub(super) struct Index {
    marks: BTreeMap<String, Revision>,
    pub(super) hidden: HashSet<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, PartialOrd, Ord)]
struct Revision {
    generation: u64,
    writer: String,
    digest: String,
}

#[derive(Serialize, Deserialize)]
struct Batch {
    format: u8,
    writer: String,
    rows: BTreeMap<String, (Revision, Value)>,
    order: Vec<String>,
}

fn digest(value: &impl Serialize) -> Result<String> {
    Ok(hex_lower(&sha256_bytes(&serde_json::to_vec(value)?)))
}

impl PersistedState {
    fn batch(&self) -> Result<Batch> {
        if !self.outbox.is_empty() {
            bail!("PENDING_DELIVERIES");
        }
        let writer = self
            .devices
            .first()
            .ok_or_else(|| anyhow!("NO_DEVICE"))?
            .device_id
            .clone();
        let mut rows = BTreeMap::new();
        let mut order = Vec::new();
        let mut add = |kind: &str, id: &str, row: Value| -> Result<()> {
            let key = format!("{kind}/{id}");
            let sum = digest(&row)?;
            let old = self.mirror.marks.get(&key);
            let mark = match old {
                Some(rev) if rev.digest == sum => rev.clone(),
                _ => Revision {
                    generation: old
                        .map_or(0, |r| r.generation)
                        .checked_add(1)
                        .ok_or_else(|| anyhow!("REVISION_LIMIT"))?,
                    writer: writer.clone(),
                    digest: sum,
                },
            };
            order.push(key.clone());
            rows.insert(key, (mark, row));
            Ok(())
        };
        for m in &self.messages {
            if self.delivery.get(&m.msg_id).map(String::as_str) == Some("cancelled") {
                continue;
            }
            let mut body = serde_json::to_value(m)?;
            // A star on the tablet must not overwrite a concurrent edit on the Mac.
            body["starred"] = json!(false);
            add("chat", &m.msg_id, body)?;
            add("star", &m.msg_id, json!(m.starred))?;
        }
        for item in &self.letters {
            add("letter", &item.letter_id, json!(item))?;
        }
        for item in &self.memories {
            add("memory", &item.entry_id, json!(item))?;
        }
        for item in &self.notes {
            add("note", &item.note_id, json!(item))?;
        }
        for item in &self.events {
            add("event", &item.event_id, json!(item))?;
        }
        for item in &self.todos {
            add("todo", &item.todo_id, json!(item))?;
        }
        for (id, status) in &self.delivery {
            if status != "cancelled" && !self.mirror.hidden.contains(id) {
                add("status", id, json!(status))?;
            }
        }
        Ok(Batch {
            format: 1,
            writer,
            rows,
            order,
        })
    }

    fn merge(&mut self, mut remote: Batch) -> Result<usize> {
        let local = self.batch()?;
        if remote.format != 1 || remote.writer == local.writer {
            bail!("WRONG_DEVICE");
        }
        for (k, (rev, _)) in &local.rows {
            self.mirror.marks.insert(k.clone(), rev.clone());
        }
        let mut changed = 0;
        if remote.order.len() != remote.rows.len() {
            bail!("BAD_ORDER");
        }
        for k in remote.order {
            let (mark, value) = remote.rows.remove(&k).ok_or_else(|| anyhow!("BAD_ROW"))?;
            let (kind, id) = k.split_once('/').ok_or_else(|| anyhow!("BAD_KEY"))?;
            if id.is_empty()
                || id.len() > 256
                || mark.generation == 0
                || mark.generation == u64::MAX
                || mark.writer.is_empty()
                || digest(&value)? != mark.digest
            {
                bail!("BAD_REVISION");
            }
            if self.mirror.hidden.contains(id) {
                continue;
            }
            let current = local.rows.get(&k);
            // Recall is terminal even when the other device was offline for several edits.
            let recall = kind == "chat" && value["recalled"] == true;
            if let Some((old, row)) = current {
                if kind == "chat" && row["recalled"] == true && !recall {
                    continue;
                }
                if old >= &mark && !(recall && row["recalled"] != true) {
                    continue;
                }
            }
            macro_rules! merge_row {
                ($collection:ident,$key:ident,$ty:ty) => {{
                    let v: $ty = serde_json::from_value(value)?;
                    if v.$key != id {
                        bail!("ROW_ID_MISMATCH");
                    }
                    if let Some(old) = self.$collection.iter_mut().find(|row| row.$key == id) {
                        *old = v;
                    } else {
                        self.$collection.push(v);
                    }
                }};
            }
            match kind {
                "chat" => {
                    let mut v: ChatMessage = serde_json::from_value(value)?;
                    if v.msg_id != id {
                        bail!("ROW_ID_MISMATCH");
                    }
                    if let Some(old) = self.messages.iter_mut().find(|m| m.msg_id == id) {
                        v.starred = old.starred;
                        *old = v;
                    } else {
                        if v.attachment.is_some() {
                            self.imported_media.insert(id.to_owned());
                        }
                        self.messages.push(v);
                    }
                }
                "star" => {
                    let msg = self
                        .messages
                        .iter_mut()
                        .find(|m| m.msg_id == id)
                        .ok_or_else(|| anyhow!("UNKNOWN_MESSAGE"))?;
                    msg.starred = value.as_bool().ok_or_else(|| anyhow!("INVALID_STAR"))?;
                }
                "letter" => merge_row!(letters, letter_id, PrivateLetter),
                "memory" => merge_row!(memories, entry_id, MemoryEntry),
                "note" => merge_row!(notes, note_id, CollabNote),
                "event" => merge_row!(events, event_id, CollabEvent),
                "todo" => merge_row!(todos, todo_id, CollabTodo),
                "status" => {
                    let status = value.as_str().ok_or_else(|| anyhow!("INVALID_STATUS"))?;
                    self.delivery.insert(id.into(), status.into());
                }
                _ => bail!("BAD_COLLECTION"),
            }
            self.mirror.marks.insert(k, mark);
            changed += 1;
        }
        self.messages.sort_by_key(|m| m.timestamp);
        self.letters.sort_by_key(|m| m.created_at);
        Ok(changed)
    }
}

impl AurumEngine {
    pub(super) fn mirror_version(&self) -> Result<Value> {
        let batch = self.state.batch()?;
        Ok(json!({"version":digest(&batch.rows)?}))
    }
    pub(super) fn mirror_export(&mut self, args: &Value) -> Result<Value> {
        self.transaction(|eng| {
            let batch = eng.state.batch()?;
            for (k, (rev, _)) in &batch.rows {
                eng.state.mirror.marks.insert(k.clone(), rev.clone());
            }
            let mut result = crate::parity::seal_encrypted_backup(
                &serde_json::to_vec(&batch)?,
                args["password"].as_str().unwrap_or(""),
            )?;
            result["version"] = json!(digest(&batch.rows)?);
            Ok(result)
        })
    }
    pub(super) fn mirror_merge(&mut self, args: &Value) -> Result<Value> {
        let bytes = crate::parity::open_encrypted_backup(
            args["backup_b64"].as_str().unwrap_or(""),
            args["password"].as_str().unwrap_or(""),
        )?;
        let batch: Batch = serde_json::from_slice(&bytes)?;
        let count = self.state.merge(batch)?;
        Ok(json!({"applied":count}))
    }
}
