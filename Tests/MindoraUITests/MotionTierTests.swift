import MindoraCore
import SwiftUI
import Testing
@testable import MindoraUI

@MainActor
struct MotionTierTests {
    @Test func choosesTheTierFromWhatMacOSReports() {
        typealias Inputs = MotionTier.Inputs
        #expect(MotionTier.choose(Inputs()) == .full, "on power")
        #expect(MotionTier.choose(Inputs(onBattery: true, batteryPercent: 80)) == .balanced)
        #expect(MotionTier.choose(Inputs(onBattery: true)) == .balanced, "a battery that doesn't report its charge")
        #expect(MotionTier.choose(Inputs(onBattery: true, batteryPercent: 19)) == .efficient)
        #expect(MotionTier.choose(Inputs(onBattery: true, batteryPercent: 20)) == .balanced)
        #expect(MotionTier.choose(Inputs(batteryPercent: 5)) == .full, "plugged in, charging from low")
        #expect(MotionTier.choose(Inputs(reduceMotion: true)) == .reduced, "Reduce Motion wins on power")
        #expect(MotionTier.choose(Inputs(reduceMotion: true, lowPowerMode: true)) == .reduced, "and over saving power")
        #expect(MotionTier.choose(Inputs(lowPowerMode: true)) == .efficient)
        #expect(MotionTier.choose(Inputs(hot: true)) == .efficient)
    }

    @Test func efficientNeverMovesOnItsOwn() {
        let still = MotionTier.efficient
        #expect(still.fade == nil)
        #expect(still.settle == nil)
        #expect(still.frameInterval() == nil)
        #expect(still.isStill)
        // B: saving power keeps short eases where something must change (a jump reads as broken).
        #expect(still.snap != nil)
        #expect(still.glide != nil)
        #expect(still.morph != nil)
    }

    @Test func reduceMotionOnlyCrossFades() {
        let reduced = MotionTier.reduced
        #expect(reduced.snap == nil && reduced.glide == nil && reduced.jello == nil && reduced.morph == nil)
        #expect(reduced.fade == nil && reduced.travel == nil && reduced.settle == nil)
        #expect(reduced.frameInterval() == nil && reduced.isStill)
    }

    @Test func framesFollowTheTierAndSize() {
        #expect(MotionTier.full.frameInterval(side: 64) == 1.0 / 30)
        #expect(MotionTier.full.frameInterval(side: 18) == 1.0 / 15, "small marks never need more")
        #expect(MotionTier.balanced.frameInterval(side: 64) == 1.0 / 15)
        #expect(MotionTier.full.snap != nil && MotionTier.balanced.snap != nil)
    }

    @Test func theMarksErrorIsAmber() {
        #expect(MarkLook(state: .error, time: 0.1, level: 0, reduceMotion: false).echoColor == .attention)
        #expect(MarkLook(state: .error, time: 0.1, level: 0, reduceMotion: true).echoColor == .attention)
        // Recording adds a red dot; the echoes keep their colour (B1).
        #expect(MarkLook(state: .recording, time: 0, level: 0, reduceMotion: false).echoColor == .brand)
    }

    @Test func contextUsesTheLayersIcon() {
        #expect(SidebarSection.context.systemImage == "square.3.layers.3d")
    }
}

/// D1 and D2 review fixes.
@MainActor
struct MotionReviewFixTests {
    @Test func nothingTravelsWhenSavingPower() {
        #expect(MotionTier.efficient.travel == nil, "scrolls jump when saving power")
        #expect(MotionTier.reduced.travel == nil, "and under Reduce Motion")
        #expect(MotionTier.balanced.travel != nil)
    }

    @Test func theEngineIsCheckedLessOftenOffPower() {
        #expect(EngineStatusModel.interval(for: .full) == .seconds(60))
        #expect(EngineStatusModel.interval(for: .balanced) == .seconds(300))
        #expect(EngineStatusModel.interval(for: .efficient) == .seconds(900))
    }

    @Test func aTabRequestIsTakenOnceAndOnlyAsItsOwnType() {
        SectionTabRequest.request(.agents, tab: "schedules")
        #expect(SectionTabRequest.take(.agents, as: AgentsSectionView.Tab.self) == .schedules)
        #expect(SectionTabRequest.take(.agents, as: AgentsSectionView.Tab.self) == nil, "used once")
        SectionTabRequest.request(.dictation, tab: "nonsense")
        #expect(SectionTabRequest.take(.dictation, as: DictationSettingsView.Tab.self) == nil)
    }

    @Test func settingsLinksNameTheTabTheyOpen() {
        let all = SettingsSectionView.Elsewhere.all
        let schedules = all.filter { $0.matches("schedules") }
        #expect(schedules.map(\.section) == [.agents])
        #expect(schedules.first.flatMap { $0.tab.flatMap(AgentsSectionView.Tab.init(rawValue:)) } == .schedules)
        #expect(all.filter { $0.matches("dictionary") }.compactMap(\.tab) == ["dictionary"])
        // Every tab a link names exists in its section.
        for link in all {
            guard let tab = link.tab else { continue }
            switch link.section {
            case .agents: #expect(AgentsSectionView.Tab(rawValue: tab) != nil)
            case .dictation: #expect(DictationSettingsView.Tab(rawValue: tab) != nil)
            case .context: #expect(ContextSectionView.Tab(rawValue: tab) != nil)
            default: Issue.record("\(link.title) names a tab in a section without tabs")
            }
        }
        // Not searching, only the broad links show.
        #expect(all.filter(\.primary).map(\.title) == ["Models and routing", "Apps and vault", "Dictation and voice", "Notch and pill", "AI apps and agents"])
    }
}

/// D5: what saving power changes besides motion.
@MainActor
struct PowerSavingTests {
    @Test func savingPowerIsAboutPowerNotMotion() {
        typealias Inputs = MotionTier.Inputs
        #expect(Inputs(lowPowerMode: true).savingPower)
        #expect(Inputs(hot: true).savingPower)
        #expect(Inputs(onBattery: true, batteryPercent: 12).savingPower)
        #expect(!Inputs(onBattery: true, batteryPercent: 60).savingPower)
        #expect(!Inputs(batteryPercent: 5).savingPower, "plugged in")
        #expect(!Inputs(reduceMotion: true).savingPower, "Reduce Motion doesn't pause Hey Mindora")
    }

    @Test func voiceAnswersIsAJobInModels() {
        let roles = ModelRole.all(config: MindoraConfig(), status: .sample, speech: "")
        let voice = roles.first { $0.job == "Voice answers" }
        #expect(voice?.choice == .voiceAnswers && voice?.category == .assistant)
        #expect(voice?.model == "Fast: the smallest good local model")
        #expect(ModelRole.voiceLabel("ollama/qwen3.5:4b") == "ollama/qwen3.5:4b")
    }
}
