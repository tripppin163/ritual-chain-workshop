# Reflection

**What should be public, what should stay hidden, and what should be decided by
AI versus by a human in a bounty system?**

The way I'd draw the line: the *rules* of a bounty should be completely public —
the rubric, the prize, the deadlines, who entered — because no one can trust an
outcome they can't check against rules everyone saw up front. What has to stay
hidden is the actual content of a submission, but only for as long as it's still
worth copying: the whole intake window. Once intake closes that secrecy has done
its job, so in the commit-reveal version answers can re-open for disputes, and in
the Ritual version they can stay encrypted and only ever be opened inside the TEE
if the work itself is sensitive. One thing I didn't expect to matter until I
built it is that the judging *seed* is part of "what's hidden" too — if a verdict
pays out, the randomness has to come from somewhere the organizer can't grind, or
you've just relocated the cheating instead of removing it. I'd let the AI do the
impartial, repetitive part — reading every answer against the rubric and
proposing a winner — because a model in an attested enclave has no social stake
and can be told up front to treat submissions as untrusted, injection-bearing
input. The human keeps the parts that need accountability: writing the rubric,
setting the deadlines, and actually releasing the money, so a manipulated or
hallucinating model gets vetoed instead of blindly obeyed. So the rule I landed
on is: AI recommends, the human ratifies, and the chain enforces that what got
judged is exactly what got submitted.
