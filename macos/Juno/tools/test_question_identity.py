"""Compile the real question guard with inert state, without launching Juno or accessing user data."""
from pathlib import Path
import subprocess
import tempfile

source = (Path(__file__).resolve().parents[1] / "Sources/WebView.swift").read_text()
start = source.index("    func isCurrentQuestion(")
end = source.index("\n    func preview(", start)
method = source[start:end]
stubs = """
struct JTQuestion { var text: String; var confirm: Bool; var answer: String? }
struct Task { var id: Int; var question: JTQuestion? }
class TaskBook { static let shared = TaskBook(); var tasks: [Task] = [] }
struct Choice { var question: String; var answered: Int? }
class Controller {
    var live = true
    var askTask: Int? = 2
    var confirm: Bool? = true
    var choice: Choice? = nil
"""
checks = """
}
let web = Controller()
let old = JTQuestion(text: "Delete the old note?", confirm: true)
let current = JTQuestion(text: "Send the message?", confirm: true)
TaskBook.shared.tasks = [Task(id: 1, question: old), Task(id: 2, question: current)]
assert(!web.isCurrentQuestion(old, taskID: 1))
assert(!web.isCurrentQuestion(old, taskID: 2))
assert(!web.isCurrentQuestion(current, taskID: nil))
assert(web.isCurrentQuestion(current, taskID: 2))
web.live = false
assert(!web.isCurrentQuestion(current, taskID: 2))
web.live = true; web.confirm = nil
assert(!web.isCurrentQuestion(current, taskID: 2))
let question = JTQuestion(text: "Which option?", confirm: false)
TaskBook.shared.tasks = [Task(id: 2, question: question)]
web.choice = Choice(question: question.text)
assert(web.isCurrentQuestion(question, taskID: 2))
assert(!web.isCurrentQuestion(question, taskID: 1))
web.choice?.answered = 0
assert(!web.isCurrentQuestion(question, taskID: 2))
web.choice?.answered = nil
TaskBook.shared.tasks[0].question?.answer = "Already answered"
assert(!web.isCurrentQuestion(question, taskID: 2))
print("PASS: only the current unanswered task can answer a live question or confirmation")
"""
with tempfile.TemporaryDirectory(prefix="juno-question-check-") as directory:
    file = Path(directory) / "check.swift"
    file.write_text(stubs + method + checks)
    subprocess.run(["xcrun", "swift", str(file)], check=True, timeout=30)
