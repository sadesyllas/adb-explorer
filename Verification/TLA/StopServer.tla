---- MODULE StopServer ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Init == s = [shown |-> 1, listener |-> 1, phase |-> "listed", enabled |-> {"target", "other"},
             active |-> {"target"}, app |-> "running", stopped |-> {}, proof |-> 0]
RequestStop ==
    /\ s.phase = "listed"
    /\ s' = [s EXCEPT !.phase = "draining", !.enabled = @ \ {"target"}]
Drain ==
    /\ s.phase = "draining"
    /\ s' = [s EXCEPT !.phase = "verify", !.active = @ \ {"target"}]
ChangeListener ==
    /\ s.listener = 1 /\ s.phase \in {"listed", "draining", "verify"}
    /\ s' = [s EXCEPT !.listener = 2]
Revalidate ==
    /\ s.phase = "verify"
    /\ s' = IF s.listener = s.shown
             THEN [s EXCEPT !.phase = "stopped", !.stopped = {"target"}, !.proof = s.listener]
             ELSE [s EXCEPT !.phase = "refused"]
Next == RequestStop \/ Drain \/ ChangeListener \/ Revalidate
Spec == Init /\ [][Next]_s
StopRequiresMatchingListenerAndDrainedRecovery ==
    s.stopped # {} => s.stopped = {"target"} /\ s.proof = s.shown /\
                       "target" \notin s.enabled \cup s.active
KeepsOtherPortAndAppActive == s.app = "running" /\ "other" \in s.enabled
NoIndividualStop == s.phase # "stopped"
NoReplacementRefusal == ~(s.listener = 2 /\ s.phase = "refused")
====
