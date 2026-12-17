import Foundation

/// Dictionary terms in Postgres, mirrored to `Paths.dictionaryMirror` after every change.
/// Scaffold stub, owned by the store worker.
public actor DictionaryStore {
    public let db: Database

    public init(db: Database) {
        self.db = db
    }

    public func list() async throws -> [DictionaryTerm] {
        throw UtterError.notImplemented("DictionaryStore.list")
    }

    /// Inserts or replaces the term with the same canonical spelling.
    @discardableResult
    public func upsert(_ term: DictionaryTerm) async throws -> DictionaryTerm {
        throw UtterError.notImplemented("DictionaryStore.upsert")
    }

    @discardableResult
    public func addAlias(_ alias: String, to canonical: String) async throws -> DictionaryTerm {
        throw UtterError.notImplemented("DictionaryStore.addAlias")
    }

    /// Returns false when no term had that canonical spelling.
    public func remove(canonical: String) async throws -> Bool {
        throw UtterError.notImplemented("DictionaryStore.remove")
    }

    /// Upserts `right` (or reuses it) and adds `wrong` to its heard-as list.
    @discardableResult
    public func fix(wrong: String, right: String) async throws -> DictionaryTerm {
        throw UtterError.notImplemented("DictionaryStore.fix")
    }
}
