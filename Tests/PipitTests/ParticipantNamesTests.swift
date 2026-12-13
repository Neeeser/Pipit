import Foundation
import Testing

@testable import PipitCore
@testable import PipitUI

@Suite("Participant names")
struct ParticipantNamesTests {
    @Test("a directory-style calendar name reads first name first")
    func aDirectoryStyleCalendarNameReadsFirstNameFirst() {
        #expect(ParticipantNames.displayName(calendar: "Ashby, Rowan") == "Rowan Ashby")
        #expect(ParticipantNames.displayName(calendar: "Ashby, Rowan - Contractor") == "Rowan Ashby")
        #expect(ParticipantNames.displayName(calendar: "van Calloway, Ines (External)") == "Ines van Calloway")
        #expect(ParticipantNames.displayName(calendar: "Rowan Ashby") == "Rowan Ashby")
        #expect(ParticipantNames.displayName(calendar: "rowan.ashby@example.com") == "rowan.ashby@example.com")
    }

    @Test("calendar attendees join the people once each")
    func calendarAttendeesJoinThePeopleOnceEach() {
        let recognised = [Participant(displayName: "Rowan Ashby", origin: .ai)]
        let merged = ParticipantNames.adding(
            calendarAttendees: [
                "Ashby, Rowan - Contractor", "rowan.ashby@example.com",
                "Calloway, Ines", "ines.calloway@example.com", "ines.calloway@example.org",
                "marlow@example.com",
            ],
            to: recognised
        )
        #expect(merged.map(\.displayName) == ["Rowan Ashby", "Ines Calloway", "marlow@example.com"])
        #expect(merged.dropFirst().allSatisfy { $0.origin == .calendar })
    }

    @Test("the meeting client's roster adds the people nobody else listed")
    func theMeetingClientsRosterAddsThePeopleNobodyElseListed() {
        let sensors = RawSensors(
            source: "zoom-dom",
            participants: [
                SensorParticipant(id: "zoom-name:marlow fenn", displayName: "Marlow Fenn", isSelf: true),
                SensorParticipant(id: "zoom-name:rowan ashby", displayName: "Rowan Ashby"),
                SensorParticipant(id: "zoom-name:ines calloway", displayName: "Inés Calloway"),
                SensorParticipant(id: "zoom-name:teo park", displayName: "Teo Park"),
                SensorParticipant(
                    id: "zoom-name:teo park ,no audio connected,video off",
                    displayName: "Teo Park ,no audio connected,video off"),
            ],
            turns: []
        )
        let merged = ParticipantNames.adding(
            roster: sensors,
            to: [
                Participant(displayName: "Rowan Ashby", origin: .ai),
                Participant(displayName: "Ines Calloway", origin: .calendar),
            ]
        )
        #expect(merged.map(\.displayName) == ["Rowan Ashby", "Ines Calloway", "Teo Park"])
        #expect(merged.last?.origin == .browser)
    }

    @Test("a comma before a suffix is not a last name's comma")
    func aCommaBeforeASuffixIsNotALastNamesComma() {
        #expect(ParticipantNames.displayName(calendar: "Teo Park, PhD") == "Teo Park, PhD")
        #expect(ParticipantNames.displayName(calendar: "Park, Jr.") == "Park, Jr.")
        #expect(ParticipantNames.displayName(calendar: "Park, Teo") == "Teo Park")
    }

    @Test("a name already listed in directory form is the same person")
    func aNameAlreadyListedInDirectoryFormIsTheSamePerson() {
        let merged = ParticipantNames.adding(
            calendarAttendees: ["Ashby, Rowan - Contractor", "  ", ""],
            to: [Participant(displayName: "Ashby, Rowan", origin: .ai)]
        )
        #expect(merged.map(\.displayName) == ["Ashby, Rowan"])
        #expect(ParticipantNames.samePerson("Inés  Calloway", "calloway, ines"))
        #expect(!ParticipantNames.samePerson("Ines Calloway", "Ines Callow"))
    }

    @Test("roster names keep the call's form and phone numbers are left out")
    func rosterNamesKeepTheCallsFormAndPhoneNumbersAreLeftOut() {
        let sensors = RawSensors(
            source: "teams-dom",
            participants: [
                SensorParticipant(id: "teams-name:park, teo", displayName: "Park, Teo"),
                SensorParticipant(id: "zoom-name:+1 555 010 0199", displayName: "+1 555 010 0199"),
            ],
            turns: []
        )
        let merged = ParticipantNames.adding(roster: sensors, to: [])
        #expect(merged.map(\.displayName) == ["Park, Teo"])
    }

    @Test("a folder rule written from a directory-style invite still finds the person")
    func aFolderRuleWrittenFromADirectoryStyleInviteStillFindsThePerson() {
        let rule = FolderRule(provider: .zoom, participants: ["Ashby, Rowan - Contractor", "Calloway, Ines"])
        let meeting = MeetingFacts(
            title: "Planning sync", provider: .zoom, startMinute: 600, weekday: 3,
            participantNames: ["Rowan Ashby", "Ines Calloway", "Teo Park"]
        )
        #expect(rule.matches(meeting))
    }
}

@Suite("Meeting review picker names")
struct MeetingReviewPickerNamesTests {
    @Test("the picker puts the invite's and the roster's people first")
    func thePickerPutsTheInvitesAndTheRostersPeopleFirst() {
        let names = MeetingReviewModel.expectedNames([
            Participant(displayName: "Rowan Ashby", origin: .human),
            Participant(displayName: "Ines Calloway", origin: .calendar),
            Participant(displayName: "Teo Park", origin: .browser),
            Participant(displayName: "Marlow Fenn", origin: .ai),
        ])
        #expect(names == ["Rowan Ashby", "Ines Calloway", "Teo Park"])
    }
}
