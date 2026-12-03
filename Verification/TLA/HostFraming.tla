---- MODULE HostFraming ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Tokens == {"OKAY", "FAIL", "bad"}
Init == s = [reply |-> "none", expected |-> 0, received |-> 0, phase |-> "status", fragments |-> 0]
Status(token) ==
    /\ s.phase = "status"
    /\ s' = [s EXCEPT !.reply = token, !.phase = IF token = "bad" THEN "malformed" ELSE "length"]
Length(bytes) ==
    /\ s.phase = "length"
    /\ s' = [s EXCEPT !.expected = bytes, !.phase = "payload"]
InvalidLength ==
    /\ s.phase = "length" /\ s' = [s EXCEPT !.phase = "malformed"]
Fragment(count) ==
    /\ s.phase = "payload" /\ count + s.received <= s.expected
    /\ s' = [s EXCEPT !.received = @ + count, !.fragments = @ + 1]
Finish ==
    /\ s.phase = "payload" /\ s.received = s.expected
    /\ s' = [s EXCEPT !.phase = IF s.reply = "OKAY" THEN "success" ELSE "diagnostic"]
EOFBeforeFrame ==
    /\ s.phase \in {"status", "length"} \/ (s.phase = "payload" /\ s.received < s.expected)
    /\ s' = [s EXCEPT !.phase = "truncated"]
Next == (\E x \in Tokens : Status(x)) \/ (\E n \in 0..3 : Length(n))
        \/ InvalidLength \/ (\E n \in 1..3 : Fragment(n)) \/ Finish \/ EOFBeforeFrame
Spec == Init /\ [][Next]_s
SuccessRequiresCompleteOKAY == s.phase = "success" => s.reply = "OKAY" /\ s.received = s.expected
FailurePreservesCompleteDiagnostic == s.phase = "diagnostic" => s.reply = "FAIL" /\ s.received = s.expected
NoFragmentedSuccess == ~(s.phase = "success" /\ s.fragments > 1)
NoEmptySuccess == ~(s.phase = "success" /\ s.expected = 0)
NoTruncatedPayload == ~(s.phase = "truncated" /\ s.received > 0)
NoFramedDiagnostic == s.phase # "diagnostic"
====
