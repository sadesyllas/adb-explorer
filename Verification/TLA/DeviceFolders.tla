---- MODULE DeviceFolders ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Phones == {"first", "second"}
Label(phone) == IF phone = "first" THEN "Phone" ELSE "Phone 2"
Init == s = [live |-> {}, cached |-> {}, history |-> <<{}>>, phase |-> "idle", disk |-> 1,
             delta |-> [added |-> {}, removed |-> {}], baseline |-> {}, observed |-> FALSE,
             relaunch |-> FALSE]
Receive(phones) ==
    /\ s.phase = "idle" /\ Len(s.history) < 4
    /\ s' = [s EXCEPT !.live = phones, !.phase = "pending", !.observed = FALSE]
Commit ==
    /\ s.phase = "pending"
    /\ s' = [s EXCEPT !.cached = s.live,
                       !.history = IF s.live = s.cached THEN @ ELSE Append(@, s.live),
                       !.disk = IF s.live = s.cached THEN @ ELSE @ + 1, !.phase = "idle"]
Relaunch ==
    /\ ~s.relaunch
    /\ s' = [s EXCEPT !.phase = "idle", !.cached = s.history[s.disk], !.relaunch = TRUE]
Enumerate(anchor) ==
    /\ s.phase = "idle" /\ ~s.observed /\ anchor \in 1..s.disk
    /\ s' = [s EXCEPT !.delta = [added |-> s.cached \ s.history[anchor], removed |-> s.history[anchor] \ s.cached],
                       !.baseline = s.history[anchor], !.observed = TRUE]
Next == (\E p \in SUBSET Phones : Receive(p)) \/ Commit \/ Relaunch \/ (\E a \in 1..4 : Enumerate(a))
Spec == Init /\ [][Next]_s
DurableCurrentSnapshot == s.cached = s.history[s.disk] /\ s.disk = Len(s.history)
DistinctLabels == Cardinality({Label(phone) : phone \in s.cached}) = Cardinality(s.cached)
ExactDelta == s.observed => /\ s.delta.added = s.cached \ s.baseline
                            /\ s.delta.removed = s.baseline \ s.cached
NoTwoPhones == s.cached # Phones
NoRemovalAfterRelaunch == ~(s.relaunch /\ s.observed /\ s.delta.removed # {})
====
