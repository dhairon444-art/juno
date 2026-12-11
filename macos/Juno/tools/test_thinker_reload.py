"""Exercise the real generation entry path with inert brains; no model, GPU or running app required."""
import ast
from pathlib import Path

source = (Path(__file__).resolve().parents[1] / "server/juno_server.py").read_text()
tree = ast.parse(source)
generate = next(node for node in ast.walk(tree) if isinstance(node, ast.FunctionDef) and node.name == "generate")
# Stop before model generation. This executes the production selection/reload branches unchanged.
stop = next(i for i, node in enumerate(generate.body)
            if isinstance(node, ast.If) and ast.unparse(node.test) == "B is None")
entry = compile(ast.fix_missing_locations(ast.Module(body=generate.body[:stop], type_ignores=[])), "generate-entry", "exec")

for wake_s, loaded, expect in [(5.0, False, "reload"), (30.0, False, "background"),
                               (None, False, "background"), (5.0, True, "reload")]:
    calls = []
    brain = object()
    state = {"use": "thinker"}
    env = dict(st=state, brains={"thinker": brain if loaded else None},
               thinker_ctl={} if wake_s is None else {"wake_s": wake_s}, THINKER_RELOAD_S=12,
               messages=[], wake_thinker=lambda msgs: calls.append("background"),
               thinker_ready=lambda msgs: calls.append("reload") or brain, trace=lambda *args: None)
    exec(entry, env)
    assert calls == [expect], (wake_s, loaded, calls)
    assert env["B"] is (brain if expect == "reload" else None)

print("PASS: fast cached thinker reloads in the turn; slow or unknown loads stay in the background")
