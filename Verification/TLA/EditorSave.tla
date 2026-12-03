---- MODULE EditorSave ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Init == s = [dest |-> "base", phase |-> "check", stage |-> FALSE, staged |-> FALSE,
             lastCheck |-> "none", overwrotePhone |-> FALSE, macCopy |-> TRUE, attempt |-> 0]
PhoneEdit ==
    /\ s.dest = "base"
    /\ s' = [s EXCEPT !.dest = "phoneEdit"]
ObserveBase ==
    /\ s.phase = "check"
    /\ s' = IF s.dest = "base"
            THEN [s EXCEPT !.stage = TRUE, !.phase = "staging"]
            ELSE [s EXCEPT !.phase = "conflict"]
StageComplete ==
    /\ s.phase = "staging"
    /\ s' = [s EXCEPT !.staged = TRUE, !.phase = "finalCheck"]
CheckAtPublication ==
    /\ s.phase = "finalCheck"
    /\ s' = IF s.dest = "base"
            THEN [s EXCEPT !.phase = "rename", !.lastCheck = "base"]
            ELSE [s EXCEPT !.phase = "conflict", !.lastCheck = s.dest]
Rename ==
    /\ s.phase = "rename"
    /\ s' = [s EXCEPT !.dest = "macEdit", !.overwrotePhone = s.dest = "phoneEdit",
                       !.phase = "reply", !.stage = FALSE]
Ack ==
    /\ s.phase = "reply" /\ s' = [s EXCEPT !.phase = "saved"]
Interrupt ==
    /\ s.phase \in {"staging", "finalCheck", "rename", "reply"}
    /\ s' = [s EXCEPT !.phase = IF @ = "reply" THEN "unconfirmed" ELSE "failed"]
Cleanup ==
    /\ s.stage /\ s.phase \in {"failed", "conflict", "unconfirmed"} /\ s' = [s EXCEPT !.stage = FALSE]
Retry ==
    /\ s.phase = "conflict" /\ ~s.stage /\ s.attempt = 0
    /\ s' = [s EXCEPT !.phase = "check", !.attempt = 1, !.lastCheck = "none", !.staged = FALSE]
Next == PhoneEdit \/ ObserveBase \/ StageComplete \/ CheckAtPublication \/ Rename \/ Ack \/ Interrupt \/ Cleanup \/ Retry
Spec == Init /\ [][Next]_s
ObservedConflictPreservesPhoneAndMac == s.phase = "conflict" => s.dest = "phoneEdit" /\ s.macCopy
PublicationRequiresStagedBytesAndComparedBase ==
    s.dest = "macEdit" => s.staged /\ s.lastCheck = "base"
PreservePhoneEditThroughRename == ~s.overwrotePhone
NoSuccessfulSave == s.phase # "saved"
NoLostReply == s.phase # "unconfirmed"
NoConflictOnRetry == ~(s.attempt = 1 /\ s.phase = "conflict")
====
