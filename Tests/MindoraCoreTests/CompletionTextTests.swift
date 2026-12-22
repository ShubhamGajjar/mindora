import Foundation
import Testing
@testable import MindoraCore

@Suite struct CompletionTextTests {
    // MARK: Token prefixes

    @Test(arguments: [
        ([1, 2, 3], [1, 2, 3, 4], 3),
        ([1, 2, 3, 4], [1, 2, 9], 2),
        ([], [1], 0),
        ([5], [6], 0),
        ([1, 2], [1, 2], 2),
    ] as [([Int32], [Int32], Int)])
    func commonPrefix(_ a: [Int32], _ b: [Int32], _ expected: Int) {
        #expect(CompletionText.commonPrefixLength(a, b) == expected)
        #expect(CompletionText.commonPrefixLength(b, a) == expected)
    }

    // MARK: Typing into the last suggestion

    @Test func typingTheStartOfASuggestionLeavesTheRest() {
        let rest = CompletionText.remainder(of: "ld, how are you", shownAfter: "Hello wor", now: "Hello worl")
        #expect(rest == "d, how are you")
    }

    @Test func theSameTextGetsTheWholeSuggestionBack() {
        #expect(CompletionText.remainder(of: " world", shownAfter: "Hello", now: "Hello") == " world")
    }

    @Test func textThatWentAnotherWayGetsNothing() {
        #expect(CompletionText.remainder(of: "ld", shownAfter: "Hello wor", now: "Hello wox") == nil)
        #expect(CompletionText.remainder(of: "ld", shownAfter: "Hello wor", now: "Hello wo") == nil)  // Backspace.
        #expect(CompletionText.remainder(of: "ld", shownAfter: "Hello wor", now: "Hello world") == nil)  // All typed.
        #expect(CompletionText.remainder(of: "ld", shownAfter: "Hello wor", now: "Hello worldly") == nil)  // Past it.
    }

    @Test func onlySpacesLeftIsNothing() {
        #expect(CompletionText.remainder(of: "ok ", shownAfter: "Sounds ", now: "Sounds ok") == nil)
    }

    @Test func aTypedCombiningMarkIsNotHiddenInThePreviousCharacter() {
        // "e" then a combining acute: the same Character count as "e" alone.
        #expect(CompletionText.remainder(of: "xyz", shownAfter: "cafe", now: "cafe\u{301}") == nil)
        #expect(CompletionText.remainder(of: "\u{301} au lait", shownAfter: "cafe", now: "cafe\u{301}") == " au lait")
    }

    // MARK: Trailing space

    @Test func oneTrailingSpaceComesOffThePromptAndTheSuggestion() {
        let prompt = CompletionText.prompt(for: "Hello ")
        #expect(prompt.text == "Hello")
        #expect(prompt.droppedSpace)
        #expect(CompletionText.suggestion(" world", droppedSpace: true) == "world")
        #expect(CompletionText.suggestion(", world", droppedSpace: true) == "")  // Would glue onto "Hello".
        #expect(CompletionText.suggestion(", world", droppedSpace: false) == ", world")
    }

    @Test func otherEndingsStayInThePrompt() {
        #expect(CompletionText.prompt(for: "Hello").droppedSpace == false)
        #expect(CompletionText.prompt(for: "Hello  ").droppedSpace == false)
        #expect(CompletionText.prompt(for: "Hello\n").text == "Hello\n")
    }

    // MARK: Prompt window

    @Test func aPromptWithinTheBudgetIsKept() {
        let tokens = Array(0..<50)
        #expect(CompletionText.window(tokens, budget: 50, keep: 0) == tokens)
    }

    @Test func aLongPromptIsCutFromTheFrontKeepingBOS() {
        let tokens = Array(0..<130)
        let window = CompletionText.window(tokens, budget: 100, keep: 1)
        #expect(window.first == 0)
        #expect(window.count - 1 <= 100)
        #expect(window.last == 129)
    }

    @Test func theCutPointMovesOnlyOnceAStep() {
        // Budget 100, step 25: from 101 to 125 tokens of body the window starts at the same token.
        let starts = (101...125).map { count in CompletionText.window(Array(0..<count), budget: 100, keep: 0).first }
        #expect(Set(starts).count == 1)
        let next = CompletionText.window(Array(0..<126), budget: 100, keep: 0).first
        #expect(next != starts.first)
    }

    // MARK: UTF-8

    @Test func aCharacterCutByATokenWaitsForItsLastBytes() {
        let heart = Array("❤".utf8)  // 3 bytes.
        let bytes = Array("Hi ".utf8) + heart.prefix(2)
        #expect(CompletionText.decodeUTF8(bytes) == "Hi ")
        #expect(CompletionText.decodeUTF8(Array("Hi ".utf8) + heart) == "Hi ❤")
        #expect(CompletionText.decodeUTF8(Array("नमस्ते".utf8)) == "नमस्ते")
        #expect(CompletionText.decodeUTF8([]) == "")
    }

    // MARK: Phrase boundaries

    @Test func aLineBreakEndsTheSuggestionBeforeIt() {
        let cut = CompletionCutter(.phrase).cut(" see you then\nBest")
        #expect(cut?.text == " see you then")
        #expect(cut?.reason == .newline)
    }

    @Test func aSentenceEndsOnceASpaceFollows() {
        let cutter = CompletionCutter(.phrase)
        #expect(cutter.cut(" by Thursday.") == nil)  // Waits for the next token.
        let cut = cutter.cut(" by Thursday. Then")
        #expect(cut?.text == " by Thursday.")
        #expect(cut?.reason == .sentenceEnd)
        #expect(cutter.cut(" version 3.5 of") == nil)
        #expect(cutter.cut(" really?\" she said")?.text == " really?\"")
        #expect(cutter.cut(" wait... what")?.text == " wait...")
        #expect(cutter.cut(" ठीक है। फिर")?.text == " ठीक है।")
        #expect(cutter.cut("好的。然后")?.text == "好的。")
    }

    @Test func stopStringsAndTheEarliestRuleWin() {
        let cutter = CompletionCutter(CompletionStopRules(stopStrings: [" --"]))
        #expect(cutter.cut(" fine -- really. Ok")?.text == " fine")
        #expect(cutter.cut(" fine -- really. Ok")?.reason == .stopString)
    }

    @Test func aCharacterLimitCutsAtAWordBreak() {
        let cutter = CompletionCutter(CompletionStopRules(maxCharacters: 12))
        let cut = cutter.cut(" one two three four")
        #expect(cut?.text == " one two")
        #expect(cut?.reason == .maxCharacters)
        #expect(CompletionCutter(CompletionStopRules(maxCharacters: 4)).cut("abcdefgh")?.text == "abcd")
    }

    @Test func theTokenLimitDropsAWordThatMayBeCut() {
        let cutter = CompletionCutter(.phrase)
        #expect(cutter.finish(" tomorrow at fiv", reason: .maxTokens) == " tomorrow at")
        #expect(cutter.finish(" tomorrow at five", reason: .maxTokens, lastWordComplete: true) == " tomorrow at five")
        #expect(cutter.finish("ld and then", reason: .maxTokens) == "ld and")
        #expect(cutter.finish(" tomorrow", reason: .maxTokens) == " tomorrow")  // The only word stays.
        #expect(cutter.finish(" tomorrow,", reason: .maxTokens) == " tomorrow,")
        #expect(cutter.finish(" the end of", reason: .endOfText) == " the end of")
        #expect(CompletionCutter(CompletionStopRules(wholeWords: false)).finish(" at fiv", reason: .maxTokens) == " at fiv")
    }

    @Test func trailingSpacesAreTrimmed() {
        #expect(CompletionCutter(.phrase).finish(" and so on  ", reason: .endOfText) == " and so on")
    }
}

@Suite struct CompletionProtocolTests {
    static let timings = CompletionTimings(
        promptTokens: 40, reusedTokens: 38, decodedTokens: 2, generatedTokens: 9, newContext: false, queueMilliseconds: 0.1,
        prefillMilliseconds: 6, generateMilliseconds: 40, totalMilliseconds: 46.1)

    @Test(arguments: [
        EngineRequest.loadModel(CompletionModelLoad(path: "/m.gguf", idleUnloadSeconds: nil)),
        .complete(CompletionRequest(requestID: 9, sessionID: "f1", textBeforeCaret: "Hi", textAfterCaret: " there")),
        .cancelCompletions(through: 12),
        .endSession(id: "f1"),
        .unloadModel,
    ])
    func requestsSurviveCoding(_ request: EngineRequest) throws {
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(EngineRequest.self, from: data) == request)
        #expect(request.isIdempotent)
    }

    @Test(arguments: [
        EngineReply.modelLoaded(CompletionModelInfo(
            path: "/m.gguf", description: "qwen35 0.8B Q4_0", sizeBytes: 1, parameters: 2, trainedContextTokens: 3,
            contextTokens: 1024, gpuOffload: true, recurrent: true, loadMilliseconds: 12, alreadyLoaded: false)),
        .completion(CompletionReply(requestID: 3, sessionID: "f", text: " world", stopReason: .maxTokens, timings: timings)),
        .done,
        .failure(EngineFailure(.cancelled, "newer")),
    ])
    func repliesSurviveCoding(_ reply: EngineReply) throws {
        let data = try JSONEncoder().encode(reply)
        #expect(try JSONDecoder().decode(EngineReply.self, from: data) == reply)
    }

    @Test func theProtocolVersionCoversCompletions() {
        #expect(EngineProtocol.version >= 2)
    }
}
