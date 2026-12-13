"""New-subject detection on 14 real pairs with the app's bge-small router (v0.19.1). Skips when the model isn't there.

    python tools/test_brief_topics.py [path to models/bge-small]
"""
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE / "server"))
MODEL = next((p for p in [Path(a) for a in sys.argv[1:]] + [HERE / "Resources/models/bge-small",
              Path("/Applications/Juno.app/Contents/Resources/models/bge-small")] if (p / "model_quantized.onnx").exists()), None)
if MODEL is None:
    print("skipped: bge-small not found")
    sys.exit(0)
from router import Router
from brief import Brief, is_new_topic
r = Router(str(MODEL)); emb = lambda xs: r.embed(xs)
def B(t):
    b = Brief();
    if t: b.apply(f"TOPIC: {t}", 1, "x")
    return b
P = [("Dinner ideas for tonight", "What's a quick idea for dinner tonight?", "Can you give me one tip to sleep better?", True),
     ("Dinner ideas for tonight", "What's a quick idea for dinner tonight?", "Tell me about the history of the Sydney Opera House.", True),
     ("Sleep tips", "Can you give me one tip to sleep better?", "Explain how a heat pump works, and why it's cheaper to run than a heater.", True),
     ("", "Hey Juno, how's it going today?", "What's a quick idea for dinner tonight?", True),
     ("Dinner ideas for tonight", "What's a quick idea for dinner tonight?", "Could it be something vegetarian with pasta?", False),
     ("Two-week Japan trip in April", "I want to plan two weeks in Japan in April, nothing too hectic.", "Kyoto or Osaka for the second week? We like quiet evenings.", False),
     ("Two-week Japan trip in April, where to stay", "Kyoto or Osaka for the second week? We like quiet evenings.", "Is the JR rail pass worth buying for us?", False),
     ("E-bike for a 9 km commute", "Is an e-bike worth it for my 9 km commute?", "There's a big hill near my place, hub motor or mid-drive?", False),
     ("How heat pumps work", "Explain how a heat pump works in winter.", "Is it cheaper than gas heating overall?", False),
     ("How heat pumps work", "Explain how a heat pump works in winter.", "Do I need a bigger unit for a two storey house?", False),
     ("E-bike for a 9 km commute", "Is an e-bike worth it for my 9 km commute?", "What should I cook for my friends on Saturday?", True),
     ("Marketing job interview prep", "Help me prepare for a marketing job interview.", "What questions should I ask them at the end?", False),
     ("Two-week Japan trip in April", "Kyoto or Osaka?", "How much should we budget per day for food there?", False),
     ("Job interview prep for a marketing role", "Help me prepare.", "How do black holes form?", True)]
ok = 0
for topic, prev, text, want in P:
    got = is_new_topic(text, B(topic), emb, prev); ok += got == want
    print(("ok  " if got == want else "MISS"), "new" if want else "same", "->", "new" if got else "same", "|", text[:52])
missed_new = sum(1 for topic, prev, text, want in P if want and not is_new_topic(text, B(topic), emb, prev))
print(f"{ok}/{len(P)} right; new subjects missed: {missed_new}")
sys.exit(1 if missed_new or ok < len(P) - 2 else 0)   # a missed new subject is the costly error
