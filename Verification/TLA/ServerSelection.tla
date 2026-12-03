---- MODULE ServerSelection ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Ports == {"A", "B"}
Init == s = [saved |-> "A", selection |-> "A", generation |-> 1,
             listener |-> [p \in Ports |-> TRUE], pending |-> "none", candidate |-> "none",
             reopened |-> FALSE, commits |-> 0]
BeginSelect(port) ==
    /\ port # s.selection /\ s.pending = "none" /\ s.listener[port] /\ s.commits < 2
    /\ s' = [s EXCEPT !.pending = port, !.candidate = port]
ListenerExits(port) ==
    /\ s.listener[port] /\ s' = [s EXCEPT !.listener[port] = FALSE]
Confirm ==
    /\ s.pending \in Ports /\ s.listener[s.pending]
    /\ s' = [s EXCEPT !.selection = s.pending, !.saved = s.pending,
                       !.generation = @ + 1, !.pending = "none", !.commits = @ + 1]
Refuse ==
    /\ s.pending \in Ports /\ ~s.listener[s.pending]
    /\ s' = [s EXCEPT !.pending = "none"]
Relaunch ==
    /\ ~s.reopened
    /\ s' = [s EXCEPT !.selection = s.saved, !.reopened = TRUE, !.pending = "none"]
Next == (\E p \in Ports : BeginSelect(p) \/ ListenerExits(p)) \/ Confirm \/ Refuse \/ Relaunch
Spec == Init /\ [][Next]_s
OnePersistedSelection == s.selection = s.saved /\ s.selection \in Ports
DiscoveryCannotChangeSelection == s.commits = 0 => s.saved = "A"
NoRestoredSwitch == ~(s.reopened /\ s.saved = "B")
NoUnavailableSavedSelection == ~(s.reopened /\ ~s.listener[s.saved])
NoLostCandidateRefusal == ~(s.commits = 0 /\ s.candidate = "B" /\ ~s.listener["B"] /\ s.pending = "none")
====
