# Context

Every call resends the conversation. When it gets too long for the model,
the harness has the model write a handoff note (the goal, the state of the
work, what is worth knowing, what is next), and goes on from that note and
your latest request, word for word.

- **When.** If the model's window is known, when what is left of it is down
  to a tenth, or to 16k tokens in a smaller one (a quarter at most). If it
  is not known, only when the API says the request is too long: nothing is
  assumed. The window comes from `providers.yaml`, from the server's list
  of models if that has it, or from `ZIGHARNESS_CONTEXT_TOKENS`.
- **By hand.** `/compact` does it now; `/compact the API design` says what
  the note must not lose.
- **What is kept.** The session keeps everything, and `zigharness show N`
  prints it all. The model, also after a resume, sees the conversation from
  the last note on.
- **If it fails,** you are told and the conversation stays as it was. Esc
  interrupts it like anything else.

`/cost` shows the numbers: the estimate is corrected by what the API last
measured.
