"""Offline regression: continuing a talk preserves multiline replies and their position in the note."""
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "server"))
from juno_common import SessionRecorder


def recorder(vault):
    return SessionRecorder(vault, "breeze:female", "Test assistant", mode="Juno",
                           model_id="test", assistant="Juno", user_side=True)


with tempfile.TemporaryDirectory() as directory:
    vault = Path(directory)
    original = recorder(vault)
    original.add_text("Compare the options.", "You", new_line=True)
    table = "| Option | Cost |\n|---|---|\n| A | $10 |\n| B | $20 |"
    original.add_text(table, "Juno", new_line=True)
    original.thinking.append(("12:00:00", "route", "Talker"))
    original.save()
    prior = original.path.read_text()

    continued = recorder(vault)
    messages = continued.resume(original.path)
    assert messages[-1]["content"] == table, messages
    assert len(messages) == 2
    continued.save()
    assert original.path.read_text() == prior, "resuming without new text must not rewrite the note"
    continued.add_text("Show the steps.", "You", new_line=True)
    detail = "```markdown\n## Steps\n- [ ] First\n- [x] Second\n```"
    continued.add_text(detail, "Juno", new_line=True)
    continued.save()
    saved = original.path.read_text()
    assert table in saved and detail in saved
    assert saved.index(table) < saved.index("*Continued ") < saved.index(detail)
    assert saved.index(detail) < saved.index("> [!abstract]- Thinking")
    continued.save()
    assert original.path.read_text() == saved, "autosave must not duplicate the continued turns"
    reopened = recorder(vault)
    messages = reopened.resume(original.path)
    assert len(messages) == 4 and messages[-1]["content"] == detail, messages
    assert messages[1]["content"] == table, messages

print("PASS: multiline replies, original order, metadata, repeated autosave and resumed context")
