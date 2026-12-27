import Lifecycle
import Testing

@Suite("Approval for an empty Android disk")
@MainActor
struct DiskSetupTests {
  @Test(arguments: [true, false])
  func manualStartAsksOnceAboutMissingDisks(accept: Bool) async {
    let setup = DiskSetup<String>()
    let start = setup.begin(mayAsk: true, hasLauncher: false)
    #expect(start.manual && start.folder == nil)
    var questions = 0
    let agreed = await setup.confirm(
      requested: { start.manual },
      enqueue: { show in show() },
      show: { questions += 1; return accept })
    #expect(agreed == accept && questions == 1)
  }

  @Test func anAutomaticStartWithoutALauncherNeedsNoRunLoopTurn() async {
    let setup = DiskSetup<String>()
    setup.approvedFolder = "new"
    let start = setup.begin(mayAsk: false, hasLauncher: false)
    #expect(!start.manual && start.folder == nil)
    let agreed = await setup.confirm(
      requested: { start.manual },
      enqueue: { _ in Issue.record("A launcher could join before the automatic start finishes"); return nil },
      show: { Issue.record("Nobody asked to start"); return true })
    #expect(!agreed)
    #expect(setup.approvedFolder == "new")
  }

  @Test(arguments: [true, false])
  func onlyAnUnaskedQuestionCanPassToALateLauncher(accept: Bool) async {
    let setup = DiskSetup<String>()
    setup.approvedFolder = "new"
    let start = setup.begin(mayAsk: true, hasLauncher: true)
    #expect(!start.manual && start.folder == nil)
    var waiting = true
    var turns = 0
    var questions = 0
    let agreed = await setup.confirm(
      requested: { waiting },
      enqueue: { show in
        turns += 1
        // The first launcher leaves before the question runs. Another
        // arrives after that check but before the task resumes.
        waiting = turns != 1
        let answer = show()
        waiting = turns < 3
        return answer
      },
      show: { questions += 1; return accept })
    #expect(agreed == accept)
    #expect(turns == 2 && questions == 1)
    #expect(setup.begin(mayAsk: true, hasLauncher: false).folder == nil)
  }

  @Test(arguments: [true, false])
  func leavingBeforeTheQuestionKeepsOneManualStart(whileQueued: Bool) async {
    let setup = DiskSetup<String>()
    setup.approvedFolder = "new"
    let start = setup.begin(mayAsk: true, hasLauncher: true)
    #expect(!start.manual && start.folder == nil)
    var waiting = whileQueued
    let agreed = await setup.confirm(
      requested: { waiting },
      enqueue: { show in waiting = false; return show() },
      show: { Issue.record("The launcher already left"); return true })
    #expect(!agreed)
    let manual = setup.begin(mayAsk: true, hasLauncher: false)
    #expect(manual.manual && manual.folder == "new")
    #expect(setup.begin(mayAsk: true, hasLauncher: false).folder == nil)
  }

  @Test(arguments: [true, false])
  func anyVisibleAnswerReplacesTheEarlierApproval(accept: Bool) async {
    let setup = DiskSetup<String>()
    setup.approvedFolder = "new"
    _ = setup.begin(mayAsk: true, hasLauncher: true)
    let agreed = await setup.confirm(
      requested: { true }, enqueue: { show in show() },
      show: {
        #expect(setup.approvedFolder == nil)
        return accept
      })
    #expect(agreed == accept)
    #expect(setup.begin(mayAsk: true, hasLauncher: false).folder == nil)
  }
}
