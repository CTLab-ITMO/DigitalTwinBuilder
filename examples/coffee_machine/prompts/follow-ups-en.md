# Follow-up corrections (English)

Send these only if the assistant's first reply needs a correction. Each one
names the single thing to fix and says what not to touch, so the model does not
re-derive the whole object and drift.

## Follow-up 1 — fraction vs percent, americano volume, production type

Used when the reply is structurally complete but writes the defect rate as `2`
instead of `0.02`, gives the americano water as 70 ml instead of 170 ml, or
returns `production_type` as an English slug.

```text
Thanks, the structure is correct. Let me clarify three numeric details so they
match the machine exactly:

1) The defect rate of 2 % is a FRACTION 0.02, not 2. Put 0.02 into
defects.rate (just as you wrote the 5 % water level as 0.05).
2) In an americano, after the 30 ml of espresso, 170 ml of hot water is added,
for 200 ml in total. additional_info currently says 70 ml — that is wrong;
change it to 170 ml (30 + 170 = 200).
3) Describe production_type in ordinary language, not as an English slug:
"demonstration beverage production — automatic coffee machine (espresso and
americano)".

Do not change anything else. Please return the full requirements JSON again.
```

## Follow-up 2 — volume mistaken for a flow rate

Used when follow-up 1 fixed the three fields but turned the 170 ml of water in
`processes[2]` into a `170 ml/s` flow rate (the real americano water flow is
3.5 ml/s).

```text
Almost everything is correct, thank you. One typo: in the processes list the
second item now says "brewing americano (30 ml espresso, then hot water
170 ml/s up to 200 ml)". 170 ml is a volume, not a flow rate. The water flow in
the americano phase is 3.5 ml/s.

Fix only that item, for example: "brewing americano (30 ml espresso at
2.0 ml/s, then hot water at 3.5 ml/s up to 200 ml)".

Do not change anything else — neither the equipment structure nor the other
fields. Return the full requirements JSON.
```
