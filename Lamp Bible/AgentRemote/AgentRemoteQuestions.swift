import Foundation
import LampCore
import LampModuleKit

/// A question asked here, from Send until the Mac says it has it, or the
/// person takes it back to edit.
struct AgentRemoteQuestion: Equatable, Identifiable {
    enum Progress: Equatable {
        /// Its writing's revision is being read, for the try this names.
        case preparing(UUID)
        /// Sent on this connection, and not answered yet.
        case sent
        /// Not on its way, and why.
        case kept(String)
    }

    /// The request it goes in, each time it's tried: what the Mac names it by.
    let id: UUID
    /// The Mac it was asked on, by its secret.
    let mac: String
    /// The chat it's for, or the key of the new chat it begins.
    fileprivate(set) var place: String
    /// It begins a new chat, rather than going on in the one `place` names:
    /// said outright, since a chat's id can look like anything.
    fileprivate(set) var startsChat: Bool
    let words: String
    /// Where the reader was when it was asked, wherever they are now.
    var reading: LampAgentRemoteReading?
    /// The writing it's about, and the words chosen in it.
    fileprivate(set) var writingID: String?
    var selection: String?
    /// Who the chat it begins is to be with, as shown when it was asked. Nil
    /// in a chat, which has its own.
    fileprivate(set) var choices: LampAgentRemoteChoices?
    /// The least the Mac's copy of the writing must be, and its body's digest.
    fileprivate(set) var writingRevision: Int?
    fileprivate(set) var writingDigest: String?
    fileprivate(set) var progress: Progress
    /// It was sent, and its connection or chat ended before an answer: the
    /// Mac may have it, and would run it again.
    fileprivate(set) var mayHaveArrived = false

    init(
        id: UUID = UUID(), mac: String, place: String, startsChat: Bool, words: String,
        reading: LampAgentRemoteReading? = nil, writingID: String? = nil, selection: String? = nil,
        choices: LampAgentRemoteChoices? = nil, progress: Progress
    ) {
        (self.id, self.mac, self.place, self.startsChat, self.words) = (id, mac, place, startsChat, words)
        (self.reading, self.writingID, self.selection) = (reading, writingID, selection)
        (self.choices, self.progress) = (choices, progress)
    }

    /// Why it hasn't gone, when it isn't on its way.
    var problem: String? {
        guard case .kept(let problem) = progress else { return nil }
        return mayHaveArrived && problem != Self.unanswered ? "\(problem) \(Self.unanswered)" : problem
    }

    static let unanswered = "The connection ended before your Mac answered, so it may have it. Check the chats before trying again."
    static let unsent = "The connection ended before it was sent."
}

/// The questions asked here and not known to have arrived, in the order asked.
///
/// Each is its own, found by its id: none is joined to another, put in its
/// place, or told from it by its words. One leaves only when the Mac names
/// it, when the person takes it back, or with its Mac.
struct AgentRemoteQuestions: Equatable {
    private(set) var all: [AgentRemoteQuestion] = []

    subscript(id: UUID) -> AgentRemoteQuestion? { all.first { $0.id == id } }

    /// Those asked on a Mac in any of these places, in the order asked.
    func asked(on mac: String, in places: [String]) -> [AgentRemoteQuestion] {
        all.filter { question in
            question.mac == mac && places.contains { LampExactID.same($0, question.place) }
        }
    }

    mutating func ask(_ question: AgentRemoteQuestion) { all.append(question) }

    /// Marks one not on its way as being tried; nil if it's on its way, so
    /// that pressed twice it goes once.
    mutating func attempt(_ id: UUID) -> UUID? {
        guard let index = index(id), all[index].problem != nil else { return nil }
        let attempt = UUID()
        all[index].progress = .preparing(attempt)
        return attempt
    }

    /// The writing as read for it: never older than it was asked about.
    mutating func stamp(_ id: UUID, revision: Int?, digest: String) {
        guard let index = index(id), (revision ?? .min) >= (all[index].writingRevision ?? .min) else { return }
        (all[index].writingRevision, all[index].writingDigest) = (revision, digest)
    }

    mutating func choose(_ id: UUID, _ choices: LampAgentRemoteChoices) { change(id) { $0.choices = choices } }

    mutating func sent(_ id: UUID) { change(id) { $0.progress = .sent } }

    mutating func keep(_ id: UUID, _ problem: String) { change(id) { $0.progress = .kept(problem) } }

    /// The chat it's for is found, or has gone and a new one is to begin.
    mutating func move(_ id: UUID, to place: String, startsChat: Bool = false, writingID: String? = nil) {
        change(id) {
            ($0.place, $0.startsChat, $0.choices) = (place, startsChat, nil)
            $0.writingID = writingID ?? $0.writingID
        }
    }

    /// Nothing is on its way without a connection.
    mutating func connectionEnded() {
        for index in all.indices {
            switch all[index].progress {
            case .kept: continue
            case .preparing: all[index].progress = .kept(AgentRemoteQuestion.unsent)
            case .sent: leaveUnanswered(all[index].id)
            }
        }
    }

    /// One sent, whose answer may not be heard any more.
    mutating func leaveUnanswered(_ id: UUID) {
        change(id) { ($0.progress, $0.mayHaveArrived) = (.kept(AgentRemoteQuestion.unanswered), true) }
    }

    /// The Mac has these. Says whether any was one of ours.
    @discardableResult
    mutating func arrived(_ ids: Set<UUID>) -> Bool {
        let before = all.count
        all.removeAll { ids.contains($0.id) }
        return all.count < before
    }

    /// Takes one not on its way back, to be edited.
    mutating func take(_ id: UUID) -> AgentRemoteQuestion? {
        guard let index = index(id), all[index].problem != nil else { return nil }
        return all.remove(at: index)
    }

    /// What was asked of a Mac goes with it.
    mutating func forget(mac: String) { all.removeAll { $0.mac == mac } }

    private func index(_ id: UUID) -> Int? { all.firstIndex { $0.id == id } }

    private mutating func change(_ id: UUID, _ body: (inout AgentRemoteQuestion) -> Void) {
        if let index = index(id) { body(&all[index]) }
    }
}
