---- MODULE WriteAdmission ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Requests == {"earlier", "overlap", "different", "thirdFolder", "otherPhone"}
Device(id) == IF id = "otherPhone" THEN "other" ELSE "phone"
Folder(id) == IF id \in {"earlier", "overlap"} THEN "sameFolder" ELSE id
Conflicts(a, b) == a # b /\ Device(a) = Device(b) /\ Folder(a) = Folder(b)
Init == s = [phase |-> [i \in Requests |-> "new"], version |-> 0,
             checkedVersion |-> [i \in Requests |-> 0], cancelledQueued |-> FALSE, overlapWaited |-> FALSE]
Running == {r \in Requests : s.phase[r] = "active"}
Queue(id) ==
    /\ s.phase[id] = "new"
    /\ s' = [s EXCEPT !.phase[id] = "queued",
                       !.overlapWaited = @ \/ (id = "overlap" /\ "earlier" \in Running)]
Admit(id) ==
    /\ s.phase[id] = "queued"
    /\ Cardinality({a \in Running : Device(a) = Device(id)}) < 2
    /\ ~ (\E a \in Running : Conflicts(a, id))
    /\ s' = [s EXCEPT !.phase[id] = "active", !.checkedVersion[id] = s.version]
Finish(id) ==
    /\ s.phase[id] = "active"
    /\ s' = [s EXCEPT !.phase[id] = "finished", !.version = IF id = "earlier" THEN 1 ELSE @]
CancelQueued(id) ==
    /\ s.phase[id] = "queued"
    /\ s' = [s EXCEPT !.phase[id] = "cancelled", !.cancelledQueued = TRUE]
Next == \E id \in Requests : Queue(id) \/ Admit(id) \/ Finish(id) \/ CancelQueued(id)
Spec == Init /\ [][Next]_s
ConflictingRequestsNeverActiveTogether == \A i, j \in Running : ~Conflicts(i, j)
AtMostTwoWritesPerPhone ==
    \A p \in {"phone", "other"} : Cardinality({a \in Running : Device(a) = p}) <= 2
NoIndependentParallelWrites == ~({"earlier", "different"} \subseteq Running)
NoOverlappingWriteRevalidatedAfterWait ==
    ~(s.overlapWaited /\ s.phase["earlier"] = "finished" /\ s.phase["overlap"] = "active" /\ s.checkedVersion["overlap"] = 1)
NoThirdRequestWaitsAtLimit ==
    ~({"earlier", "different"} \subseteq Running /\ s.phase["thirdFolder"] = "queued")
NoQueuedCancellation == ~s.cancelledQueued
====
