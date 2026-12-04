//! Backfill sync: page through recent threads and upsert into the store.
//! Idempotent — safe to re-run after crash/quit (upserts keyed on native ids).

use crate::domain::{AccountId, Message, Thread, ThreadId};
use crate::ports::{HistoryChange, MailError, MailProvider, Store, StoreError};

#[derive(Debug, thiserror::Error)]
pub enum SyncError {
    #[error(transparent)]
    Mail(#[from] MailError),
    #[error(transparent)]
    Store(#[from] StoreError),
}

/// M1 backfill: capture `historyId` FIRST (so the future delta loop has a
/// checkpoint that predates the backfill), then page newest-first through the
/// provider and upsert everything.
pub async fn backfill<M: MailProvider, S: Store>(
    provider: &M,
    store: &S,
    account_id: &AccountId,
    window_days: u32,
) -> Result<usize, SyncError> {
    let profile = provider.profile(account_id).await?;
    store.set_history_id(account_id, &profile.history_id)?;

    // Label list refresh rides the backfill (connect + sync_now). Cosmetic
    // sidebar data — a failure must not abort the mail sync.
    match provider.list_labels(account_id).await {
        Ok(labels) => store.set_labels(account_id, &labels)?,
        Err(e) => log::warn!("list_labels({account_id}) failed: {e}"),
    }

    let mut total = 0usize;
    let mut upserted: Vec<ThreadId> = Vec::new();
    let mut page_token: Option<String> = None;
    loop {
        let page = provider
            .list_recent(account_id, window_days, page_token.take())
            .await?;
        // One write per page, not one per thread and message.
        store.upsert_page(&page.threads)?;
        for (thread, _) in &page.threads {
            upserted.push(thread.id.clone());
            total += 1;
        }
        match page.next_page_token {
            Some(t) => page_token = Some(t),
            None => break,
        }
    }
    // A backfill can be the recovery path for an expired history feed, so
    // replies that arrived meanwhile must settle follow-ups here too.
    settle_follow_ups(store, account_id, &upserted)?;
    log::info!("backfill({account_id}): {total} threads");
    Ok(total)
}

/// `sync_meta` keys for the archive walk (`backfill_older`).
const META_OLDER_BEFORE_MS: &str = "older_before_ms";
const META_OLDER_CURSOR: &str = "older_cursor";
const META_OLDER_DONE: &str = "older_done";

/// Progressive backfill (DESIGN.md "Large mailboxes"): after the recent
/// window, page through everything older, at most `max_pages` pages per
/// call. The cut-off is pinned on the first call (so the page token keeps
/// addressing the same query) and the cursor is checkpointed in
/// `sync_meta` after every page, so the walk resumes across launches.
/// Returns `(threads upserted, finished)`; a finished walk is a no-op.
pub async fn backfill_older<M: MailProvider, S: Store>(
    provider: &M,
    store: &S,
    account_id: &AccountId,
    window_days: u32,
    max_pages: usize,
) -> Result<(usize, bool), SyncError> {
    if store.sync_meta_get(account_id, META_OLDER_DONE)?.as_deref() == Some("1") {
        return Ok((0, true));
    }
    let before_ms = match store
        .sync_meta_get(account_id, META_OLDER_BEFORE_MS)?
        .and_then(|v| v.parse::<i64>().ok())
    {
        Some(ms) => ms,
        None => {
            let ms = crate::domain::now_ms() - i64::from(window_days) * 86_400_000;
            store.sync_meta_set(account_id, META_OLDER_BEFORE_MS, &ms.to_string())?;
            ms
        }
    };
    let mut page_token = store
        .sync_meta_get(account_id, META_OLDER_CURSOR)?
        .filter(|t| !t.is_empty());
    let mut total = 0usize;
    for _ in 0..max_pages {
        let page = provider
            .list_before(account_id, before_ms, page_token.take())
            .await?;
        store.upsert_page(&page.threads)?;
        total += page.threads.len();
        match page.next_page_token {
            Some(t) => {
                store.sync_meta_set(account_id, META_OLDER_CURSOR, &t)?;
                page_token = Some(t);
            }
            None => {
                store.sync_meta_set(account_id, META_OLDER_CURSOR, "")?;
                store.sync_meta_set(account_id, META_OLDER_DONE, "1")?;
                log::info!("backfill_older({account_id}): +{total} threads, done");
                return Ok((total, true));
            }
        }
    }
    log::info!("backfill_older({account_id}): +{total} threads");
    Ok((total, false))
}

/// "Remind me if no reply": a follow-up reminder is satisfied the moment
/// someone else writes in the thread after it was armed. Checks each given
/// thread and clears both the schedule and the marker (locally and in the
/// cross-device map) when an inbound message newer than `follow_up_since`
/// exists. Inbound = any message without SENT; the thread's own
/// `follow_up_since` instant guards against re-upserted old mail (backfill,
/// metadata refetch) counting as a reply. Returns how many were cleared.
pub fn settle_follow_ups<S: Store>(
    store: &S,
    account_id: &AccountId,
    thread_ids: &[ThreadId],
) -> Result<usize, StoreError> {
    let mut cleared = 0usize;
    for thread_id in thread_ids {
        let Some(thread) = store.get_thread(thread_id)? else {
            continue;
        };
        let Some(since) = thread.follow_up_since else {
            continue;
        };
        let replied = store
            .list_message_meta(thread_id)?
            .iter()
            .any(|m| m.date > since && !m.label_ids.iter().any(|l| l == "SENT"));
        if !replied {
            continue;
        }
        store.set_schedule(thread_id, None)?;
        store.set_follow_up(thread_id, None)?;
        crate::devsync::record_reminder(store, account_id, thread_id, None)?;
        crate::devsync::record_follow_up(store, account_id, thread_id, None)?;
        log::info!("follow-up({thread_id}): reply arrived, reminder cleared");
        cleared += 1;
    }
    Ok(cleared)
}

/// New mail in a thread the user set aside ("Remind me" or "Need reply")
/// brings it back to the inbox, so the message can't get lost in a list
/// the user isn't looking at. Call before `messages` (the provider's fresh
/// snapshot of the thread) is upserted: a message counts when it is not in
/// the store yet, came from someone else (no SENT, no DRAFT) and landed in
/// the inbox (a filter that skips the inbox doesn't resurface). Clears the
/// reminder, the follow-up marker and the flag, locally and in the
/// cross-device map. Returns whether the thread was resurfaced.
pub fn resurface_on_new_mail<S: Store>(
    store: &S,
    account_id: &AccountId,
    thread_id: &ThreadId,
    messages: &[Message],
) -> Result<bool, StoreError> {
    let Some(thread) = store.get_thread(thread_id)? else {
        return Ok(false);
    };
    if thread.scheduled_at.is_none() && !thread.needs_reply {
        return Ok(false);
    }
    let known = store.list_message_meta(thread_id)?;
    let has = |m: &Message, l: &str| m.label_ids.iter().any(|x| x == l);
    let new_inbound = messages.iter().any(|m| {
        !known.iter().any(|k| k.id == m.id)
            && has(m, "INBOX")
            && !has(m, "SENT")
            && !has(m, "DRAFT")
    });
    if !new_inbound {
        return Ok(false);
    }
    if thread.scheduled_at.is_some() {
        store.set_schedule(thread_id, None)?;
        crate::devsync::record_reminder(store, account_id, thread_id, None)?;
    }
    if thread.follow_up_since.is_some() {
        store.set_follow_up(thread_id, None)?;
        crate::devsync::record_follow_up(store, account_id, thread_id, None)?;
    }
    if thread.needs_reply {
        store.set_needs_reply(thread_id, false)?;
        crate::devsync::record_needs_reply(store, account_id, thread_id, false)?;
    }
    log::info!("resurface({thread_id}): new mail, back in the inbox");
    Ok(true)
}

/// M2 delta loop: apply the provider's history feed since the stored
/// checkpoint, then advance the checkpoint. Falls back to a full backfill
/// when the checkpoint is missing or expired (Gmail 404s an old historyId).
/// Returns whether anything changed locally.
pub async fn delta_sync<M: MailProvider, S: Store>(
    provider: &M,
    store: &S,
    account_id: &AccountId,
    window_days: u32,
) -> Result<bool, SyncError> {
    let Some(start) = store
        .list_accounts()?
        .into_iter()
        .find(|a| &a.id == account_id)
        .and_then(|a| a.history_id)
    else {
        log::info!("delta({account_id}): no checkpoint, running backfill");
        backfill(provider, store, account_id, window_days).await?;
        return Ok(true);
    };

    let mut changes = 0usize;
    let mut touched: Vec<ThreadId> = Vec::new();
    let mut added: Vec<ThreadId> = Vec::new();
    let mut page_token: Option<String> = None;
    // Checkpoint = newest history id actually applied; never regresses even
    // if a trailing page reports nothing newer.
    let mut latest = start.clone();
    loop {
        let page = match provider
            .list_history(account_id, &start, page_token.take())
            .await
        {
            Ok(p) => p,
            Err(MailError::HistoryExpired) => {
                log::info!("delta({account_id}): history expired, re-running backfill");
                backfill(provider, store, account_id, window_days).await?;
                return Ok(true);
            }
            Err(e) => return Err(e.into()),
        };
        for change in &page.changes {
            // Before the upsert: "new" means not yet in the store.
            if let HistoryChange::MessageAdded { thread, messages } = change {
                resurface_on_new_mail(store, account_id, &thread.id, messages)?;
            }
            apply_change(store, change, &mut touched)?;
            if let HistoryChange::MessageAdded { thread, .. } = change {
                added.push(thread.id.clone());
            }
            changes += 1;
        }
        if newer_history_id(&page.latest_history_id, &latest) {
            latest = page.latest_history_id.clone();
        }
        match page.next_page_token {
            Some(t) => page_token = Some(t),
            None => break,
        }
    }
    // Threads whose messages changed in place need their derived row rebuilt.
    touched.sort();
    touched.dedup();
    for thread_id in &touched {
        refresh_thread(store, thread_id)?;
    }
    added.sort();
    added.dedup();
    settle_follow_ups(store, account_id, &added)?;
    if latest != start {
        store.set_history_id(account_id, &latest)?;
    }
    log::info!("delta({account_id}): {changes} changes");
    Ok(changes > 0)
}

fn apply_change<S: Store>(
    store: &S,
    change: &HistoryChange,
    touched: &mut Vec<ThreadId>,
) -> Result<(), StoreError> {
    match change {
        // Fresh snapshot from the provider — plain upserts, like backfill.
        HistoryChange::MessageAdded { thread, messages } => {
            store.upsert_thread_with_messages(thread, messages)?;
        }
        HistoryChange::MessageDeleted {
            thread_id,
            message_id,
        } => {
            store.delete_message(message_id)?;
            touched.push(thread_id.clone());
        }
        HistoryChange::LabelsAdded {
            thread_id,
            message_id,
            labels,
        } => {
            update_labels(store, thread_id, message_id, labels, &[])?;
            touched.push(thread_id.clone());
        }
        HistoryChange::LabelsRemoved {
            thread_id,
            message_id,
            labels,
        } => {
            update_labels(store, thread_id, message_id, &[], labels)?;
            touched.push(thread_id.clone());
        }
    }
    Ok(())
}

fn update_labels<S: Store>(
    store: &S,
    thread_id: &ThreadId,
    message_id: &str,
    add: &[String],
    remove: &[String],
) -> Result<(), StoreError> {
    // Unknown message (outside the backfill window) — nothing to update.
    // Metadata only: the write below keeps the stored bodies, and loading
    // them to flip a label read every message's HTML once per label change.
    let Some(mut m) = store
        .list_message_meta(thread_id)?
        .into_iter()
        .find(|m| m.id == message_id)
    else {
        return Ok(());
    };
    for l in add {
        if !m.label_ids.contains(l) {
            m.label_ids.push(l.clone());
        }
    }
    m.label_ids.retain(|l| !remove.contains(l));
    m.is_read = !m.label_ids.iter().any(|l| l == "UNREAD");
    store.upsert_message(&m)
}

/// True when at least one message of an opened thread was never fetched in
/// full, so the thread needs a `format=full` fetch before it renders.
///
/// Bodies arrive lazily: a thread opened earlier has them, but a reply that
/// lands afterwards through backfill or delta is metadata-tier. The test is
/// the per-message `body_fetched` flag, not "has a body": a message with no
/// text at all (an attachment alone, an empty draft) never gets one, and
/// its thread was fetched again on every open.
pub fn needs_bodies(messages: &[Message]) -> bool {
    messages.iter().any(|m| !m.body_fetched)
}

/// Union of Gmail label ids over a thread's messages — the thread-level
/// `labels` field the folder queries run on.
pub fn thread_labels_union(messages: &[Message]) -> Vec<String> {
    let mut labels: Vec<String> = Vec::new();
    for m in messages {
        for l in &m.label_ids {
            if !labels.contains(l) {
                labels.push(l.clone());
            }
        }
    }
    labels
}

/// Archive-folder semantics: a thread is "archived" when the user removed it
/// from the inbox — no INBOX, and not in a state with its own folder (TRASH,
/// SPAM, DRAFT) — AND it contains at least one received message (a message
/// without SENT). A sent-only thread (every message carries SENT) was simply
/// never in the inbox: it belongs to Sent, not Archive. A sent thread that
/// got replies and was then archived has received messages, so it correctly
/// shows in both Sent and Archive.
pub fn derive_is_archived(labels: &[String], messages: &[Message]) -> bool {
    let has = |l: &str| labels.iter().any(|x| x == l);
    !has("INBOX")
        && !has("TRASH")
        && !has("SPAM")
        && !has("DRAFT")
        && messages
            .iter()
            .any(|m| !m.label_ids.iter().any(|l| l == "SENT"))
}

/// Rebuild a thread's derived row from its stored messages after in-place
/// changes (deletes, label flips). Trashed messages stay — the Trash folder
/// lists them locally; only a thread with no messages left (permanent
/// deletes) is dropped entirely.
fn refresh_thread<S: Store>(store: &S, thread_id: &ThreadId) -> Result<(), StoreError> {
    let Some(mut t) = store.get_thread(thread_id)? else {
        return Ok(()); // never synced locally — ignore
    };
    let messages = store.list_message_meta(thread_id)?; // sorted by date
    let Some(last) = messages.last() else {
        return store.delete_thread(thread_id);
    };
    t.snippet = last.snippet.clone();
    t.last_msg_at = last.date;
    t.msg_count = messages.len() as i64;
    t.is_read = messages.iter().all(|m| m.is_read);
    t.labels = thread_labels_union(&messages);
    // Inbox/archived state is label-derived too: back-in-inbox elsewhere must
    // clear a local archive, or the thread never reappears in the local inbox.
    t.is_inbox = t.labels.iter().any(|l| l == "INBOX");
    t.is_archived = derive_is_archived(&t.labels, &messages);
    let own_email = store
        .list_accounts()?
        .into_iter()
        .find(|a| a.id == t.account_id)
        .map(|a| a.email)
        .unwrap_or_else(|| t.account_id.clone());
    let sender = list_sender(&messages, &own_email);
    t.from_summary = sender.name;
    t.last_from_addr = sender.addr;
    store.upsert_thread(&t)
}

/// Put one thread back the way the provider has it, after a change to it
/// that was only ever made here was given up (`Engine::discard_outbox`).
/// The history feed cannot do this: it reports what changed at the
/// provider, and that change never got there.
///
/// `remote` is the thread as just fetched — `None` when the provider no
/// longer has it, and then it goes here too. Messages the provider no
/// longer lists are dropped, stored bodies and the app's own state on the
/// thread (reminder, labels of its own, bundle) are kept as every upsert
/// keeps them, and the changes to the thread that are still queued are
/// applied again on top, so it keeps showing what is on its way.
pub fn restore_thread<S: Store>(
    store: &S,
    thread_id: &ThreadId,
    remote: Option<(Thread, Vec<Message>)>,
) -> Result<(), StoreError> {
    let Some((thread, messages)) = remote else {
        return store.delete_thread(thread_id);
    };
    for stored in store.list_message_meta(thread_id)? {
        if !messages.iter().any(|m| m.id == stored.id) {
            store.delete_message(&stored.id)?;
        }
    }
    store.upsert_thread_with_messages(&thread, &messages)?;
    for row in store.outbox_summaries()? {
        if row.thread_id.as_ref() != Some(thread_id) {
            continue;
        }
        if let Some(item) = store.outbox_get(row.id)? {
            store.apply_local(&item.mutation)?;
        }
    }
    Ok(())
}

/// Who a thread row names and whose avatar it shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListSender {
    /// "Priya Nair" — the `Thread::from_summary` value.
    pub name: String,
    /// "priya@acme.co" — the `Thread::last_from_addr` value.
    pub addr: String,
}

/// The person a thread row should name: the newest message's sender that is
/// not the account owner, so a thread the user just replied to keeps showing
/// the other party instead of flipping to the user's own name. A sent-only
/// thread (every message is the owner's) names the newest message's first
/// recipient — who it was written to — and only a thread with no messages
/// at all yields empty strings.
pub fn list_sender(messages: &[Message], own_email: &str) -> ListSender {
    let from = |m: &Message| ListSender {
        name: display_name(&m.from_addr),
        addr: bare_addr(&m.from_addr),
    };
    if let Some(m) = messages
        .iter()
        .rev()
        .find(|m| !is_own_message(m, own_email))
    {
        return from(m);
    }
    let Some(last) = messages.last() else {
        return ListSender {
            name: String::new(),
            addr: String::new(),
        };
    };
    match last.to_addrs.iter().find(|a| !a.trim().is_empty()) {
        Some(to) => ListSender {
            name: display_name(to),
            addr: bare_addr(to),
        },
        None => from(last),
    }
}

/// A message is the account owner's when Gmail filed it as SENT or DRAFT
/// (a draft in a thread is always the user's unsent reply) or it came from
/// the account's own address. The labels alone miss nothing sent from a
/// send-as alias, and the address alone misses a draft or sent mail whose
/// From is such an alias — so both checks run.
pub fn is_own_message(m: &Message, own_email: &str) -> bool {
    m.label_ids.iter().any(|l| l == "SENT" || l == "DRAFT")
        || (!own_email.is_empty() && bare_addr(&m.from_addr).eq_ignore_ascii_case(own_email))
}

/// Gmail history ids are numeric strings; compare numerically when possible
/// (fake ids like "hist-2" fall back to lexicographic comparison).
fn newer_history_id(candidate: &str, current: &str) -> bool {
    match (candidate.parse::<u64>(), current.parse::<u64>()) {
        (Ok(c), Ok(cur)) => c > cur,
        _ => candidate > current,
    }
}

/// One mailbox of a From / To header, taken apart: the part that names
/// the person (as written, quotes and all) and the address.
///
/// The address is the last `<…>` that stands outside a quoted string —
/// where RFC 5322 puts it. Taking the first `<` instead read
/// `"Support <alerts@bank.com>" <attacker@evil.example>` as the bank's
/// address: the sender chose which address the app showed, offered to
/// block, and matched its rules against.
fn split_mailbox(entry: &str) -> (&str, &str) {
    let mut quoted = false;
    let mut escaped = false;
    let mut open: Option<usize> = None;
    let mut address: Option<(usize, usize)> = None;
    for (i, c) in entry.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        match c {
            '\\' if quoted => escaped = true,
            '"' => quoted = !quoted,
            '<' if !quoted => open = Some(i),
            '>' if !quoted => {
                if let Some(start) = open.take() {
                    address = Some((start, i));
                }
            }
            _ => {}
        }
    }
    match address {
        Some((start, end)) => (&entry[..start], entry[start + 1..end].trim()),
        None => ("", entry.trim()),
    }
}

/// "Priya Nair <priya@acme.co>" → "Priya Nair" (falls back to the address).
pub fn display_name(from: &str) -> String {
    let (name, address) = split_mailbox(from);
    let name = name.trim();
    let name = match name.strip_prefix('"').and_then(|n| n.strip_suffix('"')) {
        // A quoted name, without its quotes and escapes.
        Some(inner) => inner.replace("\\\"", "\"").replace("\\\\", "\\"),
        None => name.trim_matches('"').to_string(),
    };
    let name = name.trim();
    if name.is_empty() {
        address.to_string()
    } else {
        name.to_string()
    }
}

/// "Priya Nair <priya@acme.co>" → "priya@acme.co".
pub fn bare_addr(from: &str) -> String {
    split_mailbox(from).1.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::ThreadFilter;
    use crate::fakes::{FakeProvider, MemStore};

    /// A discarded change is undone by asking the provider: the thread is
    /// what it is there, minus mail that is gone, plus the changes still
    /// queued; a thread the provider no longer has goes.
    #[tokio::test]
    async fn restore_thread_brings_back_the_providers_state() {
        use crate::domain::Mutation;
        let provider = FakeProvider::with_sample_data("a1", 2, 10);
        let store = MemStore::default();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();
        backfill(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();
        let id = "a1:t0".to_string();
        // The provider's view of the thread: as synced.
        let remote = (
            store.get_thread(&id).unwrap().unwrap(),
            store.list_messages(&id).unwrap(),
        );
        assert!(remote.0.is_inbox && !remote.0.is_read);

        // Archived and read here, queued; and a message only this store
        // still has.
        for mutation in [
            Mutation::Archive {
                thread_id: id.clone(),
            },
            Mutation::MarkRead {
                thread_id: id.clone(),
                read: true,
            },
        ] {
            crate::outbox::enqueue(&store, &"a1".to_string(), mutation).unwrap();
        }
        store
            .upsert_message(&Message {
                id: "a1:t0:stale".into(),
                date: 1,
                ..remote.1[0].clone()
            })
            .unwrap();
        let queued = store.outbox_list(10).unwrap();
        assert_eq!(queued.len(), 2);

        // The archive is discarded; the read change still waits.
        store.outbox_delete(queued[0].id).unwrap();
        restore_thread(&store, &id, Some(remote.clone())).unwrap();
        let restored = store.get_thread(&id).unwrap().unwrap();
        assert!(
            restored.is_inbox && !restored.is_archived,
            "the archive is undone"
        );
        assert!(restored.is_read, "the queued change still shows");
        assert_eq!(store.list_messages(&id).unwrap().len(), remote.1.len());

        // Discarded too: exactly the provider's state.
        store.outbox_delete(queued[1].id).unwrap();
        restore_thread(&store, &id, Some(remote.clone())).unwrap();
        assert_eq!(store.get_thread(&id).unwrap().unwrap(), remote.0);

        // Another thread's queue is none of this thread's business.
        let other = "a1:t1".to_string();
        restore_thread(&store, &other, None).unwrap();
        assert!(store.get_thread(&other).unwrap().is_none());
        assert!(store.get_thread(&id).unwrap().is_some());
    }

    #[tokio::test]
    async fn backfill_stores_history_id_then_threads() {
        let provider = FakeProvider::with_sample_data("a1", 25, 10); // 25 threads, page size 10
        let store = MemStore::default();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();

        let n = backfill(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        assert_eq!(n, 25, "all pages walked");
        let accounts = store.list_accounts().unwrap();
        assert_eq!(accounts[0].history_id.as_deref(), Some("hist-1"));
        let threads = store
            .list_threads(None, &ThreadFilter::Inbox, None, 100)
            .unwrap();
        assert_eq!(threads.len(), 25);
        // newest first
        assert!(threads
            .windows(2)
            .all(|w| w[0].last_msg_at >= w[1].last_msg_at));
    }

    /// The archive walk pages a bounded amount per call, resumes from its
    /// stored cursor, and is a no-op once finished.
    #[tokio::test]
    async fn backfill_older_resumes_and_finishes() {
        let provider = FakeProvider::with_sample_data("a1", 25, 10);
        let store = MemStore::default();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();
        let acc = "a1".to_string();

        let r = backfill_older(&provider, &store, &acc, 30, 2)
            .await
            .unwrap();
        assert_eq!(r, (20, false), "two pages, more to come");
        let r = backfill_older(&provider, &store, &acc, 30, 2)
            .await
            .unwrap();
        assert_eq!(r, (5, true), "resumed from the cursor, last page");
        let r = backfill_older(&provider, &store, &acc, 30, 2)
            .await
            .unwrap();
        assert_eq!(r, (0, true), "finished walk is a no-op");

        let threads = store
            .list_threads(None, &ThreadFilter::Inbox, None, 100)
            .unwrap();
        assert_eq!(threads.len(), 25);
    }

    /// A follow-up ("remind me if no reply") clears itself only when an
    /// inbound message newer than the arming instant exists — old mail
    /// re-upserted by a backfill, and the user's own sent mail, don't count.
    #[test]
    fn follow_up_clears_only_on_a_newer_inbound_message() {
        let store = MemStore::default();
        let acc = "a1".to_string();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();
        let HistoryChange::MessageAdded { thread, messages } = new_thread_change("a1", 1, 100)
        else {
            unreachable!()
        };
        store.upsert_thread(&thread).unwrap();
        // The thread's existing (older) inbound message, plus my own reply.
        for m in &messages {
            store.upsert_message(m).unwrap();
        }
        let mine = crate::domain::Message {
            id: format!("{}:sent", thread.id),
            from_addr: "me@example.com".to_string(),
            date: 140,
            label_ids: vec!["SENT".to_string()],
            ..messages[0].clone()
        };
        store.upsert_message(&mine).unwrap();
        // Armed at t=150 with a reminder a week out.
        store.set_schedule(&thread.id, Some(9_999)).unwrap();
        store.set_follow_up(&thread.id, Some(150)).unwrap();
        crate::devsync::record_reminder(&store, &acc, &thread.id, Some(9_999)).unwrap();
        crate::devsync::record_follow_up(&store, &acc, &thread.id, Some(150)).unwrap();

        // Nothing inbound after arming → stays.
        assert_eq!(
            settle_follow_ups(&store, &acc, &[thread.id.clone()]).unwrap(),
            0
        );
        let t = store.get_thread(&thread.id).unwrap().unwrap();
        assert_eq!(t.scheduled_at, Some(9_999));
        assert_eq!(t.follow_up_since, Some(150));

        // Another message from me after arming still isn't a reply.
        let mine2 = crate::domain::Message {
            id: format!("{}:sent2", thread.id),
            date: 160,
            ..mine.clone()
        };
        store.upsert_message(&mine2).unwrap();
        assert_eq!(
            settle_follow_ups(&store, &acc, &[thread.id.clone()]).unwrap(),
            0
        );

        // They reply → schedule and marker go, locally and in the sync map.
        let reply = crate::domain::Message {
            id: format!("{}:reply", thread.id),
            date: 200,
            label_ids: vec!["INBOX".to_string(), "UNREAD".to_string()],
            ..messages[0].clone()
        };
        store.upsert_message(&reply).unwrap();
        assert_eq!(
            settle_follow_ups(&store, &acc, &[thread.id.clone()]).unwrap(),
            1
        );
        let t = store.get_thread(&thread.id).unwrap().unwrap();
        assert_eq!(t.scheduled_at, None);
        assert_eq!(t.follow_up_since, None);
        let entries = store.sync_entries(&acc).unwrap();
        let tomb = |key: &str| {
            entries
                .iter()
                .find(|e| e.key == key)
                .map(|e| e.value.is_none())
        };
        assert_eq!(tomb(&crate::devsync::reminder_key(&thread.id)), Some(true));
        assert_eq!(tomb(&crate::devsync::follow_up_key(&thread.id)), Some(true));
        // Idempotent: a second pass has nothing left to clear.
        assert_eq!(
            settle_follow_ups(&store, &acc, &[thread.id.clone()]).unwrap(),
            0
        );
    }

    /// `settle_follow_ups` leaves a plain reminder (no follow-up marker)
    /// alone; new mail resurfacing it is `resurface_on_new_mail`'s job.
    #[test]
    fn plain_reminder_survives_replies() {
        let store = MemStore::default();
        let acc = "a1".to_string();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();
        let HistoryChange::MessageAdded { thread, messages } = new_thread_change("a1", 2, 100)
        else {
            unreachable!()
        };
        store.upsert_thread(&thread).unwrap();
        store.upsert_message(&messages[0]).unwrap();
        store.set_schedule(&thread.id, Some(500)).unwrap();
        let reply = crate::domain::Message {
            id: format!("{}:reply", thread.id),
            date: 200,
            ..messages[0].clone()
        };
        store.upsert_message(&reply).unwrap();
        assert_eq!(
            settle_follow_ups(&store, &acc, &[thread.id.clone()]).unwrap(),
            0
        );
        assert_eq!(
            store.get_thread(&thread.id).unwrap().unwrap().scheduled_at,
            Some(500)
        );
    }

    #[test]
    fn needs_bodies_when_any_message_is_metadata_tier() {
        let mut opened = sender_msg("a@x.com", "me@example.com", 1, &["INBOX"]);
        opened.body_text = Some("hello\n\nbye".to_string());
        opened.body_fetched = true;
        // Fetched in full and it has no text at all (an attachment alone):
        // nothing more to fetch, though it has no body.
        let mut empty = sender_msg("a@x.com", "me@example.com", 2, &["INBOX"]);
        empty.body_fetched = true;
        let later_reply = sender_msg("a@x.com", "me@example.com", 3, &["INBOX"]);

        assert!(!needs_bodies(&[]));
        assert!(!needs_bodies(&[opened.clone(), empty.clone()]));
        // A reply synced after the thread was first opened was never fetched.
        assert!(needs_bodies(&[opened, empty, later_reply.clone()]));
        assert!(needs_bodies(&[later_reply]));
    }

    #[test]
    fn display_name_variants() {
        assert_eq!(display_name("Priya Nair <p@acme.co>"), "Priya Nair");
        assert_eq!(display_name("\"Nair, Priya\" <p@acme.co>"), "Nair, Priya");
        assert_eq!(display_name("p@acme.co"), "p@acme.co");
    }

    #[test]
    fn bare_addr_variants() {
        assert_eq!(bare_addr("Priya Nair <p@acme.co>"), "p@acme.co");
        assert_eq!(bare_addr("p@acme.co"), "p@acme.co");
        assert_eq!(bare_addr("<p@acme.co>"), "p@acme.co");
        assert_eq!(bare_addr("  Priya <  p@acme.co >  "), "p@acme.co");
        assert_eq!(bare_addr(""), "");
    }

    /// The address is the one outside the quotes, whatever the display
    /// name is made to look like: a sender must not get to pick which
    /// address the row shows, "Block" offers and the rules match.
    #[test]
    fn an_address_inside_the_display_name_is_not_the_address() {
        let spoof = r#""Support <alerts@bank.com>" <attacker@evil.example>"#;
        assert_eq!(bare_addr(spoof), "attacker@evil.example");
        assert_eq!(display_name(spoof), "Support <alerts@bank.com>");
        // Escaped quotes inside the name do not end it.
        let escaped = r#""A \"<x@bank.com>\" B" <attacker@evil.example>"#;
        assert_eq!(bare_addr(escaped), "attacker@evil.example");
        assert_eq!(display_name(escaped), r#"A "<x@bank.com>" B"#);
        // Two bare pairs: the last one is where the address goes.
        assert_eq!(
            bare_addr("Bank <alerts@bank.com> <attacker@evil.example>"),
            "attacker@evil.example"
        );
        // A quote that never closes hides every bracket after it: the
        // result is not an address, and matches nobody's.
        assert_eq!(
            bare_addr(r#""Support <alerts@bank.com> <attacker@evil.example>"#),
            r#""Support <alerts@bank.com> <attacker@evil.example>"#
        );
        // What the list row is filled from.
        let m = sender_msg(spoof, "me@example.com", 1, &["INBOX"]);
        let sender = list_sender(&[m], "me@example.com");
        assert_eq!(sender.addr, "attacker@evil.example");
    }

    fn sender_msg(from: &str, to: &str, date: i64, labels: &[&str]) -> Message {
        Message {
            id: format!("m{date}"),
            thread_id: "t".to_string(),
            account_id: "me@example.com".to_string(),
            from_addr: from.to_string(),
            to_addrs: vec![to.to_string()],
            date,
            snippet: String::new(),
            body_html: None,
            body_text: None,
            label_ids: labels.iter().map(|l| l.to_string()).collect(),
            is_read: true,
            ..Default::default()
        }
    }

    /// The row keeps naming the other person after the user replies — the
    /// newest message is the user's own, so it is skipped.
    #[test]
    fn list_sender_skips_own_reply() {
        let msgs = vec![
            sender_msg(
                "Priya Nair <priya@acme.co>",
                "me@example.com",
                1,
                &["INBOX"],
            ),
            sender_msg("Me <me@example.com>", "priya@acme.co", 2, &["SENT"]),
        ];
        assert_eq!(
            list_sender(&msgs, "me@example.com"),
            ListSender {
                name: "Priya Nair".to_string(),
                addr: "priya@acme.co".to_string(),
            }
        );
    }

    /// Own mail is recognised by address alone (case-insensitively) when the
    /// SENT label is missing, and by the SENT label alone for a send-as alias.
    #[test]
    fn list_sender_recognises_own_mail_by_label_or_address() {
        let by_addr = vec![
            sender_msg(
                "Priya Nair <priya@acme.co>",
                "me@example.com",
                1,
                &["INBOX"],
            ),
            sender_msg("Me <Me@Example.com>", "priya@acme.co", 2, &[]),
        ];
        assert_eq!(list_sender(&by_addr, "me@example.com").name, "Priya Nair");
        let by_label = vec![
            sender_msg(
                "Priya Nair <priya@acme.co>",
                "me@example.com",
                1,
                &["INBOX"],
            ),
            sender_msg("Alias <alias@example.com>", "priya@acme.co", 2, &["SENT"]),
        ];
        assert_eq!(list_sender(&by_label, "me@example.com").name, "Priya Nair");
        // An unsent draft reply from a send-as alias is the user's too.
        let draft = vec![
            sender_msg(
                "Priya Nair <priya@acme.co>",
                "me@example.com",
                1,
                &["INBOX"],
            ),
            sender_msg("Alias <alias@example.com>", "priya@acme.co", 2, &["DRAFT"]),
        ];
        assert_eq!(list_sender(&draft, "me@example.com").name, "Priya Nair");
    }

    /// A later inbound message still wins: the row tracks the newest other
    /// party, not the first.
    #[test]
    fn list_sender_prefers_newest_other_party() {
        let msgs = vec![
            sender_msg(
                "Priya Nair <priya@acme.co>",
                "me@example.com",
                1,
                &["INBOX"],
            ),
            sender_msg("Me <me@example.com>", "priya@acme.co", 2, &["SENT"]),
            sender_msg("Sam Lee <sam@acme.co>", "me@example.com", 3, &["INBOX"]),
        ];
        assert_eq!(list_sender(&msgs, "me@example.com").name, "Sam Lee");
    }

    /// A sent-only thread names who it was written to, not the user.
    #[test]
    fn list_sender_names_recipient_of_sent_only_thread() {
        let msgs = vec![sender_msg(
            "Me <me@example.com>",
            "Priya Nair <priya@acme.co>",
            1,
            &["SENT"],
        )];
        assert_eq!(
            list_sender(&msgs, "me@example.com"),
            ListSender {
                name: "Priya Nair".to_string(),
                addr: "priya@acme.co".to_string(),
            }
        );
        // No recipient at all (draft-like) → fall back to the sender.
        let mut bare = msgs.clone();
        bare[0].to_addrs.clear();
        assert_eq!(list_sender(&bare, "me@example.com").name, "Me");
        assert_eq!(list_sender(&[], "me@example.com").name, "");
    }

    /// Delta sync rebuilds the derived row after an in-place change; the
    /// rebuilt row must apply the same rule, resolving the owner's address
    /// from the account record.
    #[test]
    fn refresh_thread_keeps_other_party_after_own_reply() {
        let store = MemStore::default();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();
        let HistoryChange::MessageAdded { thread, messages } = new_thread_change("a1", 1, 100)
        else {
            unreachable!()
        };
        store.upsert_thread(&thread).unwrap();
        for m in &messages {
            store.upsert_message(m).unwrap();
        }
        // sample_account("a1") has the address a1@example.com.
        let mine = crate::domain::Message {
            id: format!("{}:sent", thread.id),
            from_addr: "a1@example.com".to_string(),
            to_addrs: vec!["new@example.com".to_string()],
            date: 140,
            label_ids: vec!["SENT".to_string()],
            ..messages[0].clone()
        };
        store.upsert_message(&mine).unwrap();
        // Simulate a label flip on the reply so the row is rebuilt.
        update_labels(&store, &thread.id, &mine.id, &["STARRED".to_string()], &[]).unwrap();
        refresh_thread(&store, &thread.id).unwrap();
        let t = store.get_thread(&thread.id).unwrap().unwrap();
        assert_eq!(t.from_summary, "Newcomer");
        assert_eq!(t.last_from_addr, "new@example.com");
        assert_eq!(t.msg_count, 2);
        assert_eq!(t.last_msg_at, 140);
    }

    fn new_thread_change(account_id: &str, i: usize, date: i64) -> HistoryChange {
        let tid = format!("{account_id}:new{i}");
        let thread = crate::domain::Thread {
            id: tid.clone(),
            account_id: account_id.to_string(),
            subject: format!("New thread {i}"),
            snippet: format!("New snippet {i}"),
            last_msg_at: date,
            is_read: false,
            is_inbox: true,
            is_archived: false,
            msg_count: 1,
            from_summary: "Newcomer".to_string(),
            last_from_addr: "new@example.com".to_string(),
            scheduled_at: None,
            needs_reply: false,
            follow_up_since: None,
            suggestion: None,
            bundle_id: None,
            labels: vec!["INBOX".to_string(), "UNREAD".to_string()],
            has_attachment: false,
            priority: None,
            triage_label_ids: Vec::new(),
        };
        let message = crate::domain::Message {
            id: format!("{tid}:m0"),
            thread_id: tid,
            account_id: account_id.to_string(),
            from_addr: "Newcomer <new@example.com>".to_string(),
            to_addrs: vec![format!("{account_id}@example.com")],
            date,
            snippet: format!("New snippet {i}"),
            body_html: None,
            body_text: None,
            label_ids: vec!["INBOX".to_string(), "UNREAD".to_string()],
            is_read: false,
            ..Default::default()
        };
        HistoryChange::MessageAdded {
            thread,
            messages: vec![message],
        }
    }

    async fn synced_fixture(n: usize) -> (FakeProvider, MemStore) {
        let provider = FakeProvider::with_sample_data("a1", n, 10);
        let store = MemStore::default();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();
        backfill(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();
        (provider, store)
    }

    #[tokio::test]
    async fn delta_applies_added_message() {
        let (provider, store) = synced_fixture(3).await;
        provider.push_history(new_thread_change("a1", 0, 1_756_700_000_000), "hist-2");

        let changed = delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        assert!(changed);
        let threads = store
            .list_threads(None, &ThreadFilter::Inbox, None, 100)
            .unwrap();
        assert_eq!(threads.len(), 4);
        assert_eq!(threads[0].id, "a1:new0", "new mail sorts first");
        assert!(!threads[0].is_read);
        // checkpoint advanced → second run is a no-op
        assert_eq!(
            store.list_accounts().unwrap()[0].history_id.as_deref(),
            Some("hist-2")
        );
        let changed = delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();
        assert!(!changed);
    }

    #[tokio::test]
    async fn delta_applies_deleted_message() {
        let (provider, store) = synced_fixture(3).await;
        let victim = store
            .list_threads(None, &ThreadFilter::Inbox, None, 1)
            .unwrap()[0]
            .clone();
        provider.push_history(
            HistoryChange::MessageDeleted {
                thread_id: victim.id.clone(),
                message_id: format!("{}:m0", victim.id),
            },
            "hist-2",
        );

        let changed = delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        assert!(changed);
        // sole message gone → thread dropped entirely
        assert!(store.get_thread(&victim.id).unwrap().is_none());
        assert_eq!(
            store
                .list_threads(None, &ThreadFilter::Inbox, None, 100)
                .unwrap()
                .len(),
            2
        );
    }

    #[tokio::test]
    async fn delta_applies_label_changes() {
        let (provider, store) = synced_fixture(3).await;
        let threads = store
            .list_threads(None, &ThreadFilter::Inbox, None, 10)
            .unwrap();
        let (a, b, c) = (&threads[0], &threads[1], &threads[2]);
        // a: UNREAD added; b: INBOX removed (archive); c: trashed (Gmail
        // adds TRASH and removes INBOX)
        provider.push_history(
            HistoryChange::LabelsAdded {
                thread_id: a.id.clone(),
                message_id: format!("{}:m0", a.id),
                labels: vec!["UNREAD".to_string()],
            },
            "hist-2",
        );
        provider.push_history(
            HistoryChange::LabelsRemoved {
                thread_id: b.id.clone(),
                message_id: format!("{}:m0", b.id),
                labels: vec!["INBOX".to_string()],
            },
            "hist-3",
        );
        provider.push_history(
            HistoryChange::LabelsAdded {
                thread_id: c.id.clone(),
                message_id: format!("{}:m0", c.id),
                labels: vec!["TRASH".to_string()],
            },
            "hist-4",
        );
        provider.push_history(
            HistoryChange::LabelsRemoved {
                thread_id: c.id.clone(),
                message_id: format!("{}:m0", c.id),
                labels: vec!["INBOX".to_string()],
            },
            "hist-5",
        );

        let changed = delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        assert!(changed);
        assert!(!store.get_thread(&a.id).unwrap().unwrap().is_read);
        assert!(!store.get_thread(&b.id).unwrap().unwrap().is_inbox);
        // trashed thread stays local so the Trash folder can list it
        let c_after = store.get_thread(&c.id).unwrap().unwrap();
        assert!(c_after.labels.iter().any(|l| l == "TRASH"));
        assert!(!c_after.is_inbox && !c_after.is_archived);
        let listed = store
            .list_threads(None, &ThreadFilter::Inbox, None, 10)
            .unwrap();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].id, a.id);
        let trash = store
            .list_threads(None, &ThreadFilter::Trash, None, 10)
            .unwrap();
        assert_eq!(trash.len(), 1);
        assert_eq!(trash[0].id, c.id);
        assert_eq!(
            store.list_accounts().unwrap()[0].history_id.as_deref(),
            Some("hist-5")
        );
    }

    #[tokio::test]
    async fn delta_label_changes_update_thread_labels_union() {
        let (provider, store) = synced_fixture(1).await;
        let t = store
            .list_threads(None, &ThreadFilter::Inbox, None, 1)
            .unwrap()[0]
            .clone();
        assert_eq!(
            t.labels,
            vec!["INBOX".to_string()],
            "backfill stores the union"
        );

        provider.push_history(
            HistoryChange::LabelsAdded {
                thread_id: t.id.clone(),
                message_id: format!("{}:m0", t.id),
                labels: vec!["STARRED".to_string(), "Label_1".to_string()],
            },
            "hist-2",
        );
        delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        let after = store.get_thread(&t.id).unwrap().unwrap();
        assert!(after.labels.iter().any(|l| l == "STARRED"));
        assert!(after.labels.iter().any(|l| l == "Label_1"));
        let starred = store
            .list_threads(None, &ThreadFilter::Starred, None, 10)
            .unwrap();
        assert_eq!(starred.len(), 1);
        let labelled = store
            .list_threads(None, &ThreadFilter::Label("Label_1".to_string()), None, 10)
            .unwrap();
        assert_eq!(labelled.len(), 1);

        provider.push_history(
            HistoryChange::LabelsRemoved {
                thread_id: t.id.clone(),
                message_id: format!("{}:m0", t.id),
                labels: vec!["STARRED".to_string()],
            },
            "hist-3",
        );
        delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();
        let after = store.get_thread(&t.id).unwrap().unwrap();
        assert!(
            !after.labels.iter().any(|l| l == "STARRED"),
            "union follows removals"
        );
    }

    #[test]
    fn archive_semantics_sent_only_thread_is_not_archived() {
        let msg = |labels: &[&str]| Message {
            id: "m".to_string(),
            thread_id: "t".to_string(),
            account_id: "a1".to_string(),
            from_addr: "me@example.com".to_string(),
            to_addrs: vec![],
            date: 0,
            snippet: String::new(),
            body_html: None,
            body_text: None,
            label_ids: labels.iter().map(|s| s.to_string()).collect(),
            is_read: true,
            ..Default::default()
        };
        // Sent-only thread: never in the inbox ≠ archived — belongs to Sent.
        let sent_only = vec![msg(&["SENT"])];
        assert!(!derive_is_archived(
            &thread_labels_union(&sent_only),
            &sent_only
        ));
        // Received mail without INBOX/TRASH/SPAM/DRAFT: the user archived it.
        let archived = vec![msg(&[])];
        assert!(derive_is_archived(
            &thread_labels_union(&archived),
            &archived
        ));
        // Sent thread with an archived reply: Sent AND Archive.
        let mixed = vec![msg(&["SENT"]), msg(&[])];
        assert!(derive_is_archived(&thread_labels_union(&mixed), &mixed));
        // Still in the inbox / trash / spam / drafts → not Archive.
        for l in ["INBOX", "TRASH", "SPAM", "DRAFT"] {
            let m = vec![msg(&[l])];
            assert!(!derive_is_archived(&thread_labels_union(&m), &m), "{l}");
        }
    }

    #[tokio::test]
    async fn backfill_stores_account_labels() {
        let (_, store) = synced_fixture(1).await;
        let labels = store.list_labels().unwrap();
        assert_eq!(labels.len(), 2, "FakeProvider serves two user labels");
        assert!(labels
            .iter()
            .any(|l| l.name == "Projects" && l.account_id == "a1"));
    }

    /// New mail in a thread set aside under "Remind me" or "Need reply"
    /// brings it back to the inbox (and clears both on every device); the
    /// user's own message and a re-delivered snapshot of known mail don't.
    #[tokio::test]
    async fn delta_new_mail_resurfaces_reminded_and_needs_reply_threads() {
        let (provider, store) = synced_fixture(3).await;
        let acc = "a1".to_string();
        let inbox = store
            .list_threads(None, &ThreadFilter::Inbox, None, 10)
            .unwrap();
        let (snoozed, flagged, mine) = (inbox[0].clone(), inbox[1].clone(), inbox[2].clone());
        store.set_schedule(&snoozed.id, Some(i64::MAX)).unwrap();
        store.set_follow_up(&snoozed.id, Some(i64::MAX)).unwrap();
        crate::devsync::record_reminder(&store, &acc, &snoozed.id, Some(i64::MAX)).unwrap();
        store.set_needs_reply(&flagged.id, true).unwrap();
        crate::devsync::record_needs_reply(&store, &acc, &flagged.id, true).unwrap();
        store.set_needs_reply(&mine.id, true).unwrap();
        let in_inbox = |id: &str| {
            store
                .list_threads(None, &ThreadFilter::Inbox, None, 10)
                .unwrap()
                .iter()
                .any(|t| t.id == id)
        };
        assert!(!in_inbox(&snoozed.id) && !in_inbox(&flagged.id) && !in_inbox(&mine.id));

        // `extra` = the new message appended to the thread's snapshot.
        let added = |t: &Thread, extra: Option<Message>| {
            let mut messages = store.list_message_meta(&t.id).unwrap();
            messages.extend(extra);
            HistoryChange::MessageAdded {
                thread: t.clone(),
                messages,
            }
        };
        let reply = |t: &Thread, labels: &[&str]| {
            let mut m = store.list_message_meta(&t.id).unwrap()[0].clone();
            m.id = format!("{}:new", t.id);
            m.date += 1;
            m.label_ids = labels.iter().map(|l| l.to_string()).collect();
            Some(m)
        };

        // A snapshot of mail already known changes nothing.
        provider.push_history(added(&snoozed, None), "hist-2");
        delta_sync(&provider, &store, &acc, 30).await.unwrap();
        assert!(!in_inbox(&snoozed.id));

        provider.push_history(
            added(&snoozed, reply(&snoozed, &["INBOX", "UNREAD"])),
            "hist-3",
        );
        provider.push_history(
            added(&flagged, reply(&flagged, &["INBOX", "UNREAD"])),
            "hist-3",
        );
        provider.push_history(added(&mine, reply(&mine, &["SENT"])), "hist-3");
        delta_sync(&provider, &store, &acc, 30).await.unwrap();

        assert!(in_inbox(&snoozed.id), "reminded thread is back");
        assert!(in_inbox(&flagged.id), "needs-reply thread is back");
        assert!(!in_inbox(&mine.id), "my own message doesn't resurface");
        let s = store.get_thread(&snoozed.id).unwrap().unwrap();
        assert_eq!((s.scheduled_at, s.follow_up_since), (None, None));
        assert!(!store.get_thread(&flagged.id).unwrap().unwrap().needs_reply);
        assert!(store.get_thread(&mine.id).unwrap().unwrap().needs_reply);
        let entries = store.sync_entries(&acc).unwrap();
        let tomb = |key: &str| {
            entries
                .iter()
                .find(|e| e.key == key)
                .map(|e| e.value.is_none())
        };
        assert_eq!(tomb(&crate::devsync::reminder_key(&snoozed.id)), Some(true));
        assert_eq!(
            tomb(&crate::devsync::needs_reply_key(&flagged.id)),
            Some(true)
        );
    }

    #[tokio::test]
    async fn delta_unarchives_locally_archived_thread() {
        let (provider, store) = synced_fixture(3).await;
        let victim = store
            .list_threads(None, &ThreadFilter::Inbox, None, 1)
            .unwrap()[0]
            .clone();
        // Local archive (optimistic apply): is_archived=1, is_inbox=0.
        store
            .apply_local(&crate::domain::Mutation::Archive {
                thread_id: victim.id.clone(),
            })
            .unwrap();
        assert!(store
            .list_threads(None, &ThreadFilter::Inbox, None, 10)
            .unwrap()
            .iter()
            .all(|t| t.id != victim.id));
        // Another device moves it back to the inbox.
        provider.push_history(
            HistoryChange::LabelsAdded {
                thread_id: victim.id.clone(),
                message_id: format!("{}:m0", victim.id),
                labels: vec!["INBOX".to_string()],
            },
            "hist-2",
        );

        let changed = delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        assert!(changed);
        let t = store.get_thread(&victim.id).unwrap().unwrap();
        assert!(
            t.is_inbox && !t.is_archived,
            "remote un-archive clears local archive"
        );
        assert!(store
            .list_threads(None, &ThreadFilter::Inbox, None, 10)
            .unwrap()
            .iter()
            .any(|t| t.id == victim.id));
    }

    #[tokio::test]
    async fn delta_falls_back_to_backfill_on_expired_history() {
        let (provider, store) = synced_fixture(5).await;
        store
            .set_history_id(&"a1".to_string(), "hist-ancient")
            .unwrap();
        provider.expire_history();

        let changed = delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        assert!(changed, "fallback backfill counts as a change");
        assert_eq!(
            store
                .list_threads(None, &ThreadFilter::Inbox, None, 100)
                .unwrap()
                .len(),
            5
        );
        // checkpoint reset to the fresh profile history id
        assert_eq!(
            store.list_accounts().unwrap()[0].history_id.as_deref(),
            Some("hist-1")
        );
    }

    #[tokio::test]
    async fn delta_without_checkpoint_runs_backfill() {
        let provider = FakeProvider::with_sample_data("a1", 4, 10);
        let store = MemStore::default();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();

        let changed = delta_sync(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();

        assert!(changed);
        assert_eq!(
            store
                .list_threads(None, &ThreadFilter::Inbox, None, 100)
                .unwrap()
                .len(),
            4
        );
        assert_eq!(
            store.list_accounts().unwrap()[0].history_id.as_deref(),
            Some("hist-1")
        );
    }

    #[tokio::test]
    async fn backfill_is_idempotent() {
        let provider = FakeProvider::with_sample_data("a1", 5, 10);
        let store = MemStore::default();
        store
            .upsert_account(&crate::fakes::sample_account("a1"))
            .unwrap();
        backfill(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();
        backfill(&provider, &store, &"a1".to_string(), 30)
            .await
            .unwrap();
        assert_eq!(
            store
                .list_threads(None, &ThreadFilter::Inbox, None, 100)
                .unwrap()
                .len(),
            5
        );
    }
}
