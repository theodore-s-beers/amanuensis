# Design Brief: Lossless, Agent-Assisted Text Editor

## 1. Product vision

Build a mobile-first, LLM-assisted plain-text editor in which editing is effectively lossless. Every modification to a document is recorded in a persistent, reversible history, allowing the user or an LLM-powered agent to recover any previously recorded document state or passage.

The application should encourage exploratory writing. Users should feel comfortable deleting text, experimenting with alternative formulations, dictating rough drafts, and delegating substantial revisions to an agent, knowing that earlier content remains recoverable.

The product is fundamentally a text editor with an integrated agent, rather than a chat application that happens to generate documents.

## 2. Scope and assumptions

- Mobile-first, potentially mobile-only for the initial release.
- Plain-text documents with full Unicode support.
- Relatively short documents; support for extremely large files is not a design goal.
- Single-user editing.
- Real-time collaboration is explicitly not a goal.
- Direct text entry and voice dictation are both important.
- Persistent, effectively lossless edit history is a core feature, not an optional extension.
- Prefer conventional, simple implementation techniques over sophisticated data structures or speculative optimizations.

## 3. User interface

The primary editing interface consists of two vertically arranged panes.

### Upper pane: Document editor

A directly editable text buffer representing the current document.

The user should be able to:

- Type, dictate, paste, select, delete, and replace text.
- Navigate the document using conventional mobile editing gestures.
- Undo and redo changes.
- Inspect and navigate historical document states.
- Observe modifications made by the agent.

The editor should behave as much as possible like a conventional native mobile text editor.

### Lower pane: Agent conversation

A conversational interface to an LLM-powered agent with access to the document and its history.

The user should be able to:

- Ask questions about the document.
- Request changes to all or part of the document.
- Discuss alternative formulations without modifying the document.
- Ask the agent to locate, compare, or recover historical content.
- Enter instructions using either typing or dictation.

The conversation and document are distinct. Conversational output does not become document content unless an explicit editing operation is performed.

### Layout considerations

- The split view uses a fixed layout rather than resizable panes.
- Swiping horizontally transitions between the split view and a full-screen view of either pane (the document editor in one direction, the agent conversation in the other).
- Keyboard appearance and dismissal must be handled carefully.
- The active input destination should always be clear.
- The agent should be aware of the user's current text selection when relevant.
- Historical document states and proposed changes should be previewable.

The exact visual design is intentionally unspecified at this stage.

## 4. Text buffer representation

Use a contiguous, mutable text buffer as the initial internal representation.

For example, in Rust, a standard UTF-8 `String` would likely be sufficient. Equivalent native representations in other languages are also acceptable.

Given the expected document sizes, there is no compelling initial reason to introduce:

- Ropes
- Piece tables
- Gap buffers
- CRDTs
- Operational transformation

The cost of shifting contiguous memory during ordinary editing is expected to be negligible relative to other application costs. Alternative data structures should be considered only if representative benchmarks demonstrate a need.

Care must be taken to distinguish byte offsets, Unicode scalar values, grapheme clusters, and any indexing conventions imposed by the native editing framework.

## 5. Unified editing primitive

All document modifications should be expressible as replacement operations.

Conceptually:

```text
Edit {
    offset
    removed_text
    inserted_text
}
```

Insertion, deletion, and replacement are special cases of the same operation:

- Insertion: removed text is empty.
- Deletion: inserted text is empty.
- Replacement: both are nonempty.

Every operation is inherently reversible by exchanging the removed and inserted text.

All committed document mutations, regardless of their origin, should pass through a common editing interface that records the corresponding operation.

Sources of modifications include:

- Manual typing
- Deletion
- Paste
- Dictation
- Autocorrection
- Agent-generated changes
- Historical restoration

The implementation must ensure that native editing mechanisms cannot silently bypass history recording.

## 6. Persistent edit history

### Core guarantee

Every committed modification to a document must be recoverable. Saving, closing, reopening, undoing, or subsequently editing a document should not silently discard its historical content.

### Edits, transactions, and revisions

Distinguish between three concepts:

- **Edit:** An atomic replacement operation.
- **Transaction:** One or more edits grouped into a logically coherent action.
- **Revision:** An identifiable document state associated with the history.

A possible conceptual representation is:

```text
Revision {
    id
    parent_id
    timestamp
    origin
    edits[]
    description?
}
```

The origin identifies whether a revision was produced by the user, the agent, or the application itself.

Optional descriptions may provide additional context, particularly for agent-generated revisions.

### Undo granularity

The granularity of recorded edits should be independent of the granularity of user-facing undo.

For example, individual committed typing operations may be recorded while a conventional undo command reverses an entire word or sequence of typing.

Transient input-method composition states need not necessarily be preserved as independent revisions.

### Branching history

If the user returns to an earlier revision and begins editing, subsequent historical revisions must not be discarded.

A revision tree, represented through parent identifiers in an append-only collection, is a reasonable starting point.

The exact interaction between conventional undo/redo, revision navigation, and branching remains an implementation decision.

### Historical restoration

Restoring an earlier document state or passage should ordinarily constitute a new, reversible editing transaction.

Merely inspecting or previewing a historical revision should not modify the document.

### Snapshots

Periodic full-document snapshots may be used to accelerate reconstruction of historical states.

Snapshots are an optimization, not a substitute for retaining the underlying edit history. They need not be implemented initially unless reconstruction performance warrants them.

## 7. Agent capabilities

The agent should have programmatic access to both the current document and its revision history through a small, well-defined tool interface.

Potential tools include:

| Tool               | Purpose                                            |
| ------------------ | -------------------------------------------------- |
| `get_document`     | Retrieve current document contents and revision ID |
| `get_selection`    | Retrieve the current user selection                |
| `replace_range`    | Replace a specified range of current text          |
| `apply_edits`      | Apply multiple edits as an atomic transaction      |
| `list_revisions`   | Inspect revision history and metadata              |
| `get_revision`     | Reconstruct a historical document state            |
| `diff_revisions`   | Compare two document states                        |
| `search_history`   | Search historical content, including deleted text  |
| `restore_revision` | Restore a complete historical state                |

These names and interfaces are illustrative rather than prescribed.

### Historical retrieval

The agent should be able to respond to requests such as:

- "Recover the paragraph I deleted yesterday."
- "Find the original formulation of this sentence."
- "Show me the different versions of the introduction."
- "Restore the earlier conclusion but keep everything else."
- "Did I previously write anything about this subject?"
- "Return to the version before we shortened the second paragraph."

The agent should locate historical content rather than attempt to regenerate it from memory.

Exact recovery must be performed by deterministic application code.

### History-navigation strategies

The agent may use several complementary approaches:

- Search over recorded insertions and deletions.
- Search over reconstructed historical document states.
- Inspection of timestamps, revision metadata, and descriptions.
- Comparison of historical revisions.
- Binary-search-like traversal to locate particular transitions.

Binary search may be useful when the relevant predicate is monotonic across a range of revisions. More general search strategies are needed when content has been repeatedly added, removed, or rewritten.

Initially, ordinary substring search and selective revision reconstruction should be sufficient. Embeddings, vector databases, and semantic indexes are not initial requirements.

### Context management

The entire document history should not automatically be included in every model request.

The agent should retrieve relevant historical material on demand through its tools.

## 8. Agent editing semantics

Agent-generated document modifications must use the same editing and history-recording mechanisms as manual modifications.

A substantial agent-generated revision should ordinarily be applied as a coherent transaction, rather than as a sequence of streamed token-level mutations.

Agent editing operations should specify the revision against which they were prepared. If the user has modified the document in the meantime, the application should detect the stale revision and avoid blindly applying outdated offsets.

The application should support a clear distinction between:

- Discussing potential changes.
- Previewing proposed changes.
- Applying changes.
- Reversing applied changes.

The precise confirmation policy is an open UX decision.

## 9. Persistence and durability

Document contents, revision history, metadata, and associated conversations should survive application termination and device restart.

An embedded database such as SQLite is a strong candidate for local persistence.

Important requirements:

- Atomic persistence of editing transactions.
- Crash-safe recovery.
- Stable revision identifiers.
- Retention of abandoned history branches.
- Efficient reconstruction of historical document states.
- No silent history truncation.
- Consistency between the materialized document and its recorded history.

Mobile application suspension and unexpected termination should be considered normal operating conditions.

The application should distinguish ordinary deletion of text from intentional, permanent destruction of historical content. Users must have a way to purge sensitive material or delete a document and its associated history.

## 10. Voice input

Dictation should be a first-class input mechanism.

There are two distinct dictation destinations:

- The document, where dictated speech becomes document content.
- The agent conversation, where dictated speech becomes an instruction or question.

Dictation into the document must participate in the same reversible edit-history mechanism as typed text.

Native platform dictation should be considered before developing a custom speech-recognition pipeline.

## 11. Implementation philosophy

Prioritize:

- Simple data structures.
- Deterministic editing operations.
- Comprehensive history retention.
- Native mobile text-editing behavior.
- Strong invariants and testability.
- Minimal infrastructure.
- Clear separation between the document engine, persistence layer, agent interface, and UI.

If targeting iOS initially, Swift, native text-editing components such as `UITextView`, and SQLite are plausible implementation choices.

These technology choices are suggestions, not requirements.

The novelty of the application should reside primarily in its interaction model and its intelligent use of document history, rather than in unconventional underlying text-editor technology.

## 12. Initial MVP

The first functional implementation should demonstrate:

1. A mobile interface containing a document editor and agent conversation.
2. Direct typing, selection, and native dictation.
3. A contiguous text buffer with unified replacement operations.
4. Persistent, reversible edit history.
5. Undo and redo without destruction of historical content.
6. Reconstruction and preview of arbitrary historical revisions.
7. Agent access to current document contents.
8. Agent-generated editing transactions.
9. Agent-assisted retrieval and restoration of previously deleted content.
10. Persistence across application restarts.

Advanced formatting, cloud synchronization, collaboration, semantic indexing, and sophisticated document-management features can be deferred.

## 13. Testing priorities

The document engine should be independently testable.

Important properties include:

- Applying an edit and its inverse reproduces the exact original text.
- Any recorded revision can be reconstructed exactly.
- Editing after undo does not destroy abandoned historical states.
- Restoring an earlier revision is itself reversible.
- Unicode text remains valid through arbitrary supported editing sequences.
- Invalid offsets and stale revision identifiers are rejected safely.
- Failed transactions do not leave partially modified documents.
- Persisted history reconstructs the correct document after restart.

Property-based testing would be especially appropriate for the editing and revision-history mechanisms.

## 14. Open design decisions

The following questions remain intentionally unresolved:

- Initial target platform and implementation language.
- Native versus cross-platform UI.
- LLM provider and agent harness.
- Exact database schema and history serialization format.
- Undo grouping and transaction boundaries.
- User-facing representation of branching history.
- Confirmation and preview policies for agent-generated modifications.
- Document import and export formats.
- Backup and cross-device synchronization.
- Privacy controls for sending current or historical document content to remote models.

Resolve these incrementally, favoring the simplest implementation that satisfies the core product requirements.

## Central design principle

The application should never require the user or the language model to remember text that the application itself can preserve.

The language model is responsible for understanding intent, locating relevant content, and proposing modifications. The document engine is responsible for exactness, reversibility, durability, and recovery.
