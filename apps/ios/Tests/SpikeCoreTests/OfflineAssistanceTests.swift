import Foundation
import XCTest
@testable import SpikeCore

final class OfflineAssistanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let fixture = "Can we practice at three?"

    func testNeedsFreshExplicitlyStagedSnapshot() throws {
        var assistance = OfflineAssistance()
        let missing = ManualSnapshot(text: fixture, createdAt: now, revision: nil)
        let future = ManualSnapshot(text: fixture, createdAt: now.addingTimeInterval(1))
        for scope in [nil, missing, future] {
            XCTAssertFalse(OfflineAssistance.canRequest(snapshot: scope, at: now))
            assistance.request(.reply, snapshot: scope, at: now)
            XCTAssertEqual(assistance.state, .contextChanged)
            XCTAssertNil(assistance.copy(snapshot: scope, at: now))
        }

        let valid = ManualSnapshot(text: fixture, createdAt: now)
        XCTAssertTrue(OfflineAssistance.canRequest(snapshot: valid, at: now))
        XCTAssertNil(OfflineAssistance().state.result)
    }

    func testThreeActionsReturnDistinctDeterministicMockTextForSameSnapshot() throws {
        let snapshot = ManualSnapshot(text: fixture, createdAt: now)
        var keyboard = OfflineAssistance()
        var app = OfflineAssistance()
        var results = Set<String>()
        for action in AssistanceAction.allCases {
            keyboard.request(action, snapshot: snapshot, at: now)
            app.request(action, snapshot: snapshot, at: now)
            let shown = try XCTUnwrap(keyboard.state.result)
            let copied = try XCTUnwrap(app.copy(snapshot: snapshot, at: now))
            XCTAssertEqual(shown, copied)
            XCTAssertEqual(copied.action, action)
            XCTAssertEqual(copied.expiresAt, snapshot.expiresAt)
            XCTAssertFalse(copied.text.contains(fixture))
            results.insert(copied.text)
        }
        XCTAssertEqual(results.count, 3)
    }

    func testReplacementRevocationAndExpiryInvalidatePreviewAndCopy() {
        let original = ManualSnapshot(text: fixture, createdAt: now)
        let replacement = ManualSnapshot(text: fixture, createdAt: now)

        for (scope, instant) in [
            (replacement as ManualSnapshot?, now),
            (nil, now),
            (original, original.expiresAt),
        ] {
            var assistance = OfflineAssistance()
            assistance.request(.reply, snapshot: original, at: now)
            XCTAssertNotNil(assistance.state.result)
            XCTAssertNil(assistance.copy(snapshot: scope, at: instant))
            XCTAssertEqual(assistance.state, .contextChanged)
            assistance.recheck(snapshot: original, at: now)
            XCTAssertNil(assistance.copy(snapshot: original, at: now))
        }
    }

    func testChangedSelectedTextUnderSameRevisionInvalidatesCopy() {
        let revision = UUID()
        let original = ManualSnapshot(text: fixture, createdAt: now, revision: revision)
        let altered = ManualSnapshot(text: "Synthetic practice was cancelled.", createdAt: now, revision: revision)
        var assistance = OfflineAssistance()
        assistance.request(.reply, snapshot: original, at: now)
        XCTAssertNotNil(assistance.state.result)

        XCTAssertNil(assistance.copy(snapshot: altered, at: now), "A revision cannot authorize changed content")
        XCTAssertEqual(assistance.state, .contextChanged)
        XCTAssertNil(assistance.copy(snapshot: original, at: now))
    }

    func testManualCapsuleContainsOnlyTheSelectedTextAndAnonymousScope() throws {
        let original = ManualSnapshot(text: fixture, createdAt: now)
        let capsule = try XCTUnwrap(original.context(at: now))
        let encoded = try JSONEncoder().encode(capsule)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        let message = try XCTUnwrap(messages.first)

        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(message["text"] as? String, fixture)
        XCTAssertEqual(message["speaker"] as? String, "unknown")
        XCTAssertEqual(message["order"] as? Int, 0)
        XCTAssertEqual(message["source_ref"] as? String, "manual:\(try XCTUnwrap(original.revision))")
        XCTAssertNil(message["bounds"])
        XCTAssertEqual(body["draft"] as? String, "")
        XCTAssertEqual(body["recipient_verified"] as? Bool, false)
        XCTAssertEqual(body["history_complete"] as? Bool, false)
        XCTAssertNotEqual(capsule.sessionID, ManualSnapshot(text: fixture, createdAt: now).context(at: now)?.sessionID)
        XCTAssertNil(original.context(at: original.expiresAt))
    }

    func testReplyOffersTwoDifferentStrategiesWithTradeoffs() throws {
        let snapshot = ManualSnapshot(text: fixture, createdAt: now)
        var assistance = OfflineAssistance()
        assistance.request(.reply, snapshot: snapshot, at: now)
        let result = try XCTUnwrap(assistance.copy(snapshot: snapshot, at: now))

        guard case let .reply(primary, alternate) = result.answer else {
            return XCTFail("Reply must show both choices")
        }
        XCTAssertNotEqual(primary.strategy, alternate.strategy)
        XCTAssertNotEqual(primary.text, alternate.text)
        XCTAssertFalse(primary.tradeoff.isEmpty)
        XCTAssertFalse(alternate.tradeoff.isEmpty)
    }

    func testTraditionalChineseSuggestionsRemainBoundToTheirSnapshot() throws {
        let snapshot = ManualSnapshot(text: "明天下午三點可以嗎？", createdAt: now)
        let language = OfflineResponseLanguage.forReply(to: snapshot.text)
        XCTAssertEqual(language, .traditionalChinese)
        XCTAssertEqual(OfflineResponseLanguage.forReply(to: fixture), .english)
        XCTAssertEqual(OfflineResponseLanguage.forReply(to: "明日は会えますか？"), .english)
        var assistance = OfflineAssistance()
        assistance.request(.reply, snapshot: snapshot, at: now, language: language)
        let reply = try XCTUnwrap(assistance.copy(snapshot: snapshot, at: now))
        XCTAssertEqual(reply.text, "我先確認一下，再回覆你。")
        XCTAssertNil(assistance.copy(snapshot: snapshot, at: snapshot.expiresAt))

        assistance.request(.understand, snapshot: snapshot, at: now, language: .traditionalChinese)
        XCTAssertEqual(assistance.copy(snapshot: snapshot, at: now)?.text, "選取的文字裡有問號。 說話者的意圖仍不確定。")

        assistance.request(.review, snapshot: snapshot, at: now, language: .traditionalChinese)
        XCTAssertTrue(try XCTUnwrap(assistance.copy(snapshot: snapshot, at: now)).text.contains("確認人名"))

        let english = ManualSnapshot(text: fixture, createdAt: now)
        assistance.request(.reply, snapshot: english, at: now, language: .traditionalChinese, replyLanguage: .english)
        let localizedEnglish = try XCTUnwrap(assistance.copy(snapshot: english, at: now))
        guard case let .reply(primary, _) = localizedEnglish.answer else { return XCTFail("Expected a reply") }
        XCTAssertEqual(primary.strategy, "先回覆收到")
        XCTAssertEqual(primary.text, "Let me check and get back to you.")
    }

    func testCancelRemovesCopyEligibilityUntilExplicitNewRequest() {
        let snapshot = ManualSnapshot(text: fixture, createdAt: now)
        var assistance = OfflineAssistance()
        assistance.request(.review, snapshot: snapshot, at: now)
        assistance.cancel()
        XCTAssertEqual(assistance.state, .cancelled)
        assistance.recheck(snapshot: snapshot, at: now)
        XCTAssertNil(assistance.copy(snapshot: snapshot, at: now))
        assistance.request(.understand, snapshot: snapshot, at: now)
        XCTAssertEqual(assistance.copy(snapshot: snapshot, at: now)?.action, .understand)
    }

    func testToneReviewUsesObservedWordingWithoutGuessingHowTheOtherPersonFeels() throws {
        let direct = ManualSnapshot(text: "你必須現在回答。", createdAt: now)
        let question = ManualSnapshot(text: "三點方便嗎？", createdAt: now)
        let directReview = try XCTUnwrap(OfflineToneReview(snapshot: direct, at: now))
        let questionReview = try XCTUnwrap(OfflineToneReview(snapshot: question, at: now))

        XCTAssertTrue(directReview.advice.contains("期限"))
        XCTAssertTrue(directReview.reason.contains("必須"))
        XCTAssertTrue(directReview.tradeoff.contains("沒看到完整對話"))
        XCTAssertTrue(questionReview.advice.contains("保留原句"))
        XCTAssertTrue(questionReview.reason.contains("沒有明顯"))
        XCTAssertNotEqual(directReview.tradeoff, questionReview.tradeoff)
    }

    func testToneReviewDefersWhenTheUserHasNotIsolatedTheDraft() throws {
        let multiline = ManualSnapshot(text: "三點方便嗎？\n你必須現在回答。", createdAt: now)
        let review = try XCTUnwrap(OfflineToneReview(snapshot: multiline, at: now))
        XCTAssertTrue(review.advice.contains("只確認要檢查的那句"))
        XCTAssertTrue(review.reason.contains("多行"))
        XCTAssertTrue(review.tradeoff.contains("不知道哪一行是草稿"))
    }

    func testToneReviewIsBoundToFreshConfirmedText() throws {
        let original = ManualSnapshot(text: "可以改成下午嗎？", createdAt: now)
        let review = try XCTUnwrap(OfflineToneReview(snapshot: original, at: now))
        let edited = ManualSnapshot(text: "你必須現在改。", createdAt: now, revision: original.revision)
        let replacement = ManualSnapshot(text: original.text, createdAt: now)

        XCTAssertTrue(review.matches(snapshot: original, at: now))
        XCTAssertFalse(review.matches(snapshot: replacement, at: now))
        XCTAssertFalse(review.matches(snapshot: edited, at: now))
        XCTAssertFalse(review.matches(snapshot: nil, at: now))
        XCTAssertFalse(review.matches(snapshot: original, at: original.expiresAt))
        XCTAssertNil(OfflineToneReview(snapshot: nil, at: now))
        XCTAssertNil(OfflineToneReview(snapshot: original, at: original.expiresAt))
    }

    func testLegacySnapshotStillDecodesButCannotAuthorizeSuggestions() throws {
        let data = try JSONEncoder().encode(ManualSnapshot(text: fixture, createdAt: now, revision: nil))
        let decoded = try JSONDecoder().decode(ManualSnapshot.self, from: data)
        XCTAssertEqual(decoded.text, fixture)
        XCTAssertTrue(decoded.isCurrent(at: now))
        XCTAssertFalse(OfflineAssistance.canRequest(snapshot: decoded, at: now))
    }
}

private extension OfflineAssistance.State {
    var result: OfflineSuggestion? {
        if case let .result(suggestion) = self { return suggestion }
        return nil
    }
}
