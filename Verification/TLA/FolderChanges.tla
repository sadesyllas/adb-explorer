---- MODULE FolderChanges ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Names == {"file", "directory"}
Views == [Names -> {"absent", "v1", "v2"}]
Empty == [n \in Names |-> "absent"]
Present(view) == {n \in Names : view[n] # "absent"}
Init ==
    s = [remote |-> Empty, pending |-> Empty, phase |-> "idle", history |-> <<Empty>>,
         worldChanges |-> 0, publications |-> 0, delta |-> [before |-> Empty, after |-> Empty, removed |-> {}, updated |-> {}], domain |-> "none", reloaded |-> FALSE]
Change(view) ==
    /\ s.worldChanges < 2 /\ view # s.remote
    /\ s' = [s EXCEPT !.remote = view, !.worldChanges = @ + 1]
Sample == /\ s.phase = "idle" /\ s.publications < 3
          /\ s' = [s EXCEPT !.phase = "sampled", !.pending = s.remote]
Current == s.history[Len(s.history)]
Publish == /\ s.phase = "sampled"
           /\ s' = [s EXCEPT !.phase = "idle", !.history = IF s.pending = Current THEN @ ELSE Append(@, s.pending),
                              !.publications = @ + 1]
Reopen == /\ ~s.reloaded /\ s' = [s EXCEPT !.reloaded = TRUE, !.phase = "idle"]
Observe(anchor, domain) ==
    /\ s.domain = "none" /\ anchor \in 1..Len(s.history)
    /\ LET before == s.history[anchor]
           present == Present(Current)
       IN s' = [s EXCEPT !.domain = domain,
          !.delta = [before |-> before, after |-> Current, removed |-> Present(before) \ present,
                     updated |-> {n \in present : Current[n] # before[n]}]]
Next == (\E v \in Views : Change(v)) \/ Sample \/ Publish \/ Reopen \/
        (\E a \in 1..4, d \in {"directory", "workingSet"} : Observe(a, d))
Spec == Init /\ [][Next]_s
NoIdenticalAnchorAdvance == \A i \in 2..Len(s.history) : s.history[i - 1] # s.history[i]
DeltaReconstructsSnapshot ==
    s.domain # "none" =>
        \A n \in Names :
            s.delta.after[n] = CASE n \in s.delta.updated -> s.delta.after[n]
                                 [] n \in s.delta.removed -> "absent"
                                 [] OTHER -> s.delta.before[n]
DistinctUpdatesAndRemovals ==
    s.domain # "none" => /\ s.delta.updated \cap s.delta.removed = {}
                         /\ \A n \in s.delta.updated : s.delta.after[n] # "absent" /\ s.delta.after[n] # s.delta.before[n]
NoChangedMetadata == ~(s.domain # "none" /\ s.delta.before["file"] = "v1" /\ s.delta.after["file"] = "v2")
NoWorkingSetRemovalAfterRelaunch ==
    ~(s.reloaded /\ s.domain = "workingSet" /\ s.delta.removed # {})
====
