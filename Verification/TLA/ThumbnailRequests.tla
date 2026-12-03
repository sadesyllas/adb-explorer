---- MODULE ThumbnailRequests ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Items == {"media", "other"}
Versions == {"v1", "v2"}
Kind == {"file", "link", "absent"}
Job == [phase |-> "queued", stage |-> FALSE, sampled |-> "v1", sampledKind |-> "file",
        output |-> "none", delivered |-> "none", validAtDelivery |-> FALSE, cleaned |-> FALSE, cancelledStage |-> FALSE]
Init == s = [current |-> [i \in Items |-> "v1"], kinds |-> [i \in Items |-> "file"],
             jobs |-> [i \in Items |-> Job], cancelled |-> FALSE, finished |-> "none"]
Change(id, kind) ==
    /\ s.current[id] = "v1"
    /\ s' = [s EXCEPT !.current[id] = "v2", !.kinds[id] = kind]
Start(id) ==
    /\ ~s.cancelled /\ s.finished = "none" /\ s.jobs[id].phase = "queued"
    /\ s' = [s EXCEPT !.jobs[id].phase = "fetching"]
AcquireOriginal(id) ==
    /\ s.jobs[id].phase = "fetching" /\ ~s.cancelled
    /\ s.current[id] = s.jobs[id].sampled /\ s.kinds[id] = "file"
    /\ s' = [s EXCEPT !.jobs[id].phase = "rendering", !.jobs[id].stage = TRUE]
CannotRead(id) ==
    /\ s.jobs[id].phase = "fetching"
    /\ s' = [s EXCEPT !.jobs[id].phase = "ready", !.jobs[id].output = "error"]
Render(id, result) ==
    /\ s.jobs[id].phase = "rendering" /\ ~s.cancelled
    /\ s' = [s EXCEPT !.jobs[id].phase = "ready", !.jobs[id].stage = FALSE,
                       !.jobs[id].output = result, !.jobs[id].cleaned = TRUE]
Deliver(id) ==
    /\ s.jobs[id].phase = "ready" /\ ~s.cancelled /\ s.finished = "none"
    /\ LET current == s.current[id] = s.jobs[id].sampled /\ s.kinds[id] = s.jobs[id].sampledKind
       IN s' = [s EXCEPT !.jobs[id].phase = "done", !.jobs[id].validAtDelivery = current,
                         !.jobs[id].delivered = IF current THEN s.jobs[id].output ELSE "error"]
Cancel ==
    /\ s.finished = "none" /\ s' = [s EXCEPT !.cancelled = TRUE, !.finished = "cancelled"]
Cleanup(id) ==
    /\ s.cancelled /\ s.jobs[id].stage
    /\ s' = [s EXCEPT !.jobs[id].stage = FALSE, !.jobs[id].cleaned = TRUE, !.jobs[id].cancelledStage = TRUE]
Finish ==
    /\ s.finished = "none" /\ \A id \in Items : s.jobs[id].phase = "done"
    /\ s' = [s EXCEPT !.finished = "complete"]
Next == (\E id \in Items : Start(id) \/ AcquireOriginal(id) \/ CannotRead(id) \/ Deliver(id) \/ Cleanup(id) \/
        (\E k \in Kind : Change(id, k)) \/ (\E r \in {"bytes", "fallback"} : Render(id, r))) \/ Cancel \/ Finish
Spec == Init /\ [][Next]_s
ContentOrFallbackRevalidatedAtDelivery ==
    \A id \in Items : s.jobs[id].delivered \in {"bytes", "fallback"} => s.jobs[id].validAtDelivery
NormalCompletionAfterAllItemsAndCleanup ==
    s.finished = "complete" => \A id \in Items : s.jobs[id].phase = "done" /\ ~s.jobs[id].stage
NoMixedOutcomes == ~(s.finished = "complete" /\ s.jobs["other"].delivered = "error" /\ s.jobs["media"].delivered = "bytes")
NoCancelledStageCleanup == ~(s.finished = "cancelled" /\ \E id \in Items : s.jobs[id].cancelledStage)
NoStaleRejection == ~(s.jobs["media"].output = "bytes" /\ s.jobs["media"].delivered = "error")
NoFallbackDelivery == s.jobs["media"].delivered # "fallback"
====
