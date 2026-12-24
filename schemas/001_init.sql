-- NEP (Neural-inspired Episodic & Policy Memory Engine)
-- Initial SQLite Schema: WAL + FTS5 + Bi-Temporal Memories + Canonical Knowledge
--
-- Connection PRAGMAs applied on every database open:
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA busy_timeout = 5000;
PRAGMA foreign_keys = ON;
PRAGMA temp_store = MEMORY;
PRAGMA mmap_size = 268435456;
PRAGMA cache_size = -64000;

-- ============================================================================
-- 1. Tier 0: Hot Entity Summary Cache (O(1) lookup at session start)
-- ============================================================================
CREATE TABLE IF NOT EXISTS entity_summaries (
    entity_id TEXT PRIMARY KEY,
    entity_type TEXT NOT NULL DEFAULT 'customer',
    summary_text TEXT NOT NULL DEFAULT '',
    last_summarized_memory_id INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL
);

-- ============================================================================
-- 2. Provenance: Raw Episodes (audit trail for extracted facts)
-- ============================================================================
CREATE TABLE IF NOT EXISTS episodes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_id TEXT NOT NULL,
    session_id TEXT NOT NULL,
    source_type TEXT NOT NULL DEFAULT 'chat',
    raw_content TEXT NOT NULL,
    reference_time TEXT NOT NULL,
    created_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_episodes_entity_session
    ON episodes(entity_id, session_id, created_at DESC);

-- ============================================================================
-- 3. Tier 2: Bi-Temporal Atomic Memories (Hebbian boost + EMA feedback + Decay)
-- ============================================================================
CREATE TABLE IF NOT EXISTS memories (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_id TEXT NOT NULL,
    fact_text TEXT NOT NULL,
    fact_normalized TEXT NOT NULL,
    tier TEXT NOT NULL DEFAULT 'episodic'
        CHECK (tier IN ('core', 'preference', 'episodic', 'working')),
    access_count INTEGER NOT NULL DEFAULT 1,
    last_accessed_at INTEGER NOT NULL,
    feedback_weight REAL NOT NULL DEFAULT 0.5
        CHECK (feedback_weight >= 0.0 AND feedback_weight <= 1.0),
    created_at INTEGER NOT NULL,
    valid_from TEXT NOT NULL,
    valid_until TEXT DEFAULT NULL,
    superseded_by INTEGER DEFAULT NULL REFERENCES memories(id),
    source_episode_id INTEGER DEFAULT NULL REFERENCES episodes(id),
    -- L2-normalized binary embedding with 1-byte codec header:
    --   0x01 = little-endian f32, 0x02 = Sq8 (f64 scale + i8[]),
    --   0x03 = little-endian f64, 0x00 = zero-norm sentinel
    embedding BLOB DEFAULT NULL,
    embedding_model TEXT DEFAULT NULL
);

CREATE INDEX IF NOT EXISTS idx_memories_active
    ON memories(entity_id, valid_until, tier);

CREATE INDEX IF NOT EXISTS idx_memories_superseded
    ON memories(superseded_by)
    WHERE superseded_by IS NOT NULL;

-- Duplicate lookup for content-only saves (NEP #35).
CREATE INDEX IF NOT EXISTS idx_memories_text
    ON memories(entity_id, fact_text)
    WHERE valid_until IS NULL;

-- ============================================================================
-- 4. Full-Text Search Index for Memories (SQLite FTS5)
-- ============================================================================
CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
    fact_text,
    fact_normalized,
    entity_id UNINDEXED,
    content='memories',
    content_rowid='id',
    tokenize='unicode61 remove_diacritics 2',
    prefix='2 3'
);

CREATE TRIGGER IF NOT EXISTS trg_memories_ai AFTER INSERT ON memories BEGIN
    INSERT INTO memories_fts(rowid, fact_text, fact_normalized, entity_id)
    VALUES (new.id, new.fact_text, new.fact_normalized, new.entity_id);
END;

CREATE TRIGGER IF NOT EXISTS trg_memories_ad AFTER DELETE ON memories BEGIN
    INSERT INTO memories_fts(memories_fts, rowid, fact_text, fact_normalized, entity_id)
    VALUES ('delete', old.id, old.fact_text, old.fact_normalized, old.entity_id);
END;

CREATE TRIGGER IF NOT EXISTS trg_memories_au AFTER UPDATE OF fact_text, fact_normalized ON memories BEGIN
    INSERT INTO memories_fts(memories_fts, rowid, fact_text, fact_normalized, entity_id)
    VALUES ('delete', old.id, old.fact_text, old.fact_normalized, old.entity_id);
    INSERT INTO memories_fts(rowid, fact_text, fact_normalized, entity_id)
    VALUES (new.id, new.fact_text, new.fact_normalized, new.entity_id);
END;

-- ============================================================================
-- 5. Lightweight 1-Hop Entity Relationship Graph
-- ============================================================================
CREATE TABLE IF NOT EXISTS memory_edges (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_id TEXT NOT NULL,
    subject_name TEXT NOT NULL,
    predicate TEXT NOT NULL,
    object_name TEXT NOT NULL,
    memory_id INTEGER NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
    valid_until TEXT DEFAULT NULL
);

CREATE INDEX IF NOT EXISTS idx_edges_lookup
    ON memory_edges(entity_id, subject_name, valid_until);

CREATE INDEX IF NOT EXISTS idx_edges_reverse
    ON memory_edges(entity_id, object_name, valid_until);

-- ============================================================================
-- 6. Tier 1: Read-Only Canonical Knowledge Documents (Policies, SOPs, Docs)
-- ============================================================================
CREATE TABLE IF NOT EXISTS canonical_docs (
    doc_id TEXT PRIMARY KEY,
    category TEXT NOT NULL,
    title TEXT NOT NULL,
    content TEXT NOT NULL,
    content_normalized TEXT NOT NULL,
    file_hash TEXT NOT NULL,
    embedding BLOB DEFAULT NULL,
    updated_at INTEGER NOT NULL
);

CREATE VIRTUAL TABLE IF NOT EXISTS canonical_docs_fts USING fts5(
    title,
    content,
    content_normalized,
    category UNINDEXED,
    content='canonical_docs',
    content_rowid='rowid',
    tokenize='unicode61 remove_diacritics 2'
);

CREATE TRIGGER IF NOT EXISTS trg_canonical_docs_ai AFTER INSERT ON canonical_docs BEGIN
    INSERT INTO canonical_docs_fts(rowid, title, content, content_normalized, category)
    VALUES (new.rowid, new.title, new.content, new.content_normalized, new.category);
END;

CREATE TRIGGER IF NOT EXISTS trg_canonical_docs_ad AFTER DELETE ON canonical_docs BEGIN
    INSERT INTO canonical_docs_fts(canonical_docs_fts, rowid, title, content, content_normalized, category)
    VALUES ('delete', old.rowid, old.title, old.content, old.content_normalized, old.category);
END;

CREATE TRIGGER IF NOT EXISTS trg_canonical_docs_au AFTER UPDATE OF title, content, content_normalized ON canonical_docs BEGIN
    INSERT INTO canonical_docs_fts(canonical_docs_fts, rowid, title, content, content_normalized, category)
    VALUES ('delete', old.rowid, old.title, old.content, old.content_normalized, old.category);
    INSERT INTO canonical_docs_fts(rowid, title, content, content_normalized, category)
    VALUES (new.rowid, new.title, new.content, new.content_normalized, new.category);
END;
