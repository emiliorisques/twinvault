import Foundation
import XCTest
@testable import TwinVault

/// Private before/after measurement of related meetings on a COPY of the
/// real vault. Prints counts only: no titles, names or addresses.
///
///     TWINVAULT_MEASURE_ROOT=/path/to/copy swift test --filter RelatedMeetingsMeasurementTests
///
/// «Before» is the same build with every e-mail removed, which is exactly
/// d874548's behaviour (e-mails only add links).
final class RelatedMeetingsMeasurementTests: XCTestCase {
    func testMeasureRelatedMeetingsBeforeAndAfterEmails() async throws {
        guard let root = ProcessInfo.processInfo.environment["TWINVAULT_MEASURE_ROOT"] else {
            throw XCTSkip("Set TWINVAULT_MEASURE_ROOT to a copy of the vault to run this private measurement.")
        }
        let repository = try SQLiteMeetingRepository(paths: VaultPaths(root: URL(fileURLWithPath: root)))
        let all = try await repository.meetings().filter { $0.status == .completed }
        let team = AttendeeEmail.defaultInternalDomains
        func external(_ m: Meeting) -> Set<String> { AttendeeEmail.external(m.attendeeEmails, internalDomains: team) }
        func companies(_ m: Meeting) -> Set<String> {
            Set(external(m).compactMap { AttendeeEmail.companyDomain(of: $0, internalDomains: team) })
        }
        let withExternal = all.filter { !external($0).isEmpty }
        let sample = Array(withExternal.sorted { $0.startDate > $1.startDate }.prefix(20))
        var stripped = all
        for index in stripped.indices { stripped[index].attendeeEmails = [] }

        struct Tally { var shown = 0, supported = 0, contradicted = 0, unknown = 0, empty = 0 }
        func classify(_ target: Meeting, _ related: [Meeting], into tally: inout Tally) {
            tally.shown += related.count
            if related.isEmpty { tally.empty += 1 }
            for item in related {
                let real = all.first { $0.id == item.id } ?? item
                if external(real).isEmpty { tally.unknown += 1 }
                else if !external(real).isDisjoint(with: external(target)) || !companies(real).isDisjoint(with: companies(target)) {
                    tally.supported += 1
                } else { tally.contradicted += 1 }
            }
        }
        var before = Tally(), after = Tally()
        for target in sample {
            var bare = target; bare.attendeeEmails = []
            classify(target, MeetingPreparationBuilder.related(to: bare, in: stripped), into: &before)
            classify(target, MeetingPreparationBuilder.related(to: target, in: all), into: &after)
        }
        print("""
        MEASURE meetings=\(all.count) withExternalEmails=\(withExternal.count) sample=\(sample.count)
        MEASURE before shown=\(before.shown) sameContactOrCompany=\(before.supported) otherContact=\(before.contradicted) noEmails=\(before.unknown) emptyLists=\(before.empty)
        MEASURE after  shown=\(after.shown) sameContactOrCompany=\(after.supported) otherContact=\(after.contradicted) noEmails=\(after.unknown) emptyLists=\(after.empty)
        """)
    }
}
