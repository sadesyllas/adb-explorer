---- MODULE FinderRefresh ----
EXTENDS Naturals, FiniteSets

CONSTANT Control
VARIABLE s
PassIDs == 1..3
Required == {"root", "workingSet"}
Targets == Required \cup {"phone", "visited"}
Active == {id \in PassIDs : s.passes[id] \in {"loading", "loaded", "signalling"}}

Init ==
    s = [activeDevice |-> TRUE, queued |-> FALSE, quitting |-> FALSE, reasons |-> {}, starts |-> 0,
         passes |-> [id \in PassIDs |-> "unused"], loaded |-> [id \in PassIDs |-> {}],
         sent |-> [id \in PassIDs |-> {}], paused |-> FALSE, failure |-> 0, coalesced |-> FALSE]

Request(reason) ==
    /\ ~s.quitting /\ reason \notin s.reasons
    /\ s' = [s EXCEPT !.queued = TRUE, !.reasons = @ \cup {reason},
                       !.coalesced = @ \/ (\E id \in Active : s.passes[id] = "signalling")]

RemovePhone ==
    /\ s.activeDevice /\ s' = [s EXCEPT !.activeDevice = FALSE]

Begin ==
    /\ s.queued /\ ~s.paused /\ ~s.quitting /\ s.starts < 3
    /\ Active = {} \/ Control = "parallelRefresh"
    /\ LET id == s.starts + 1
       IN s' = [s EXCEPT !.queued = FALSE, !.passes[id] = "loading", !.starts = id]

LoadTargets(id) ==
    /\ s.passes[id] = "loading"
    /\ s' = [s EXCEPT !.passes[id] = "loaded", !.loaded[id] = IF s.activeDevice THEN Targets ELSE Required]

DispatchSignals(id) ==
    /\ s.passes[id] = "loaded"
    /\ s' = [s EXCEPT !.passes[id] = "signalling", !.sent[id] = s.loaded[id]]

Complete(id) ==
    /\ s.passes[id] = "signalling"
    /\ s' = [s EXCEPT !.passes[id] = "complete"]

Failure(id) ==
    /\ s.passes[id] \in {"loading", "signalling"} /\ s.failure = 0
    /\ s' = [s EXCEPT !.passes[id] = IF s.passes[id] = "loading" THEN "loadError" ELSE "signalError",
                       !.paused = TRUE, !.queued = TRUE, !.failure = id]

BackoffCompletes ==
    /\ s.paused /\ s' = [s EXCEPT !.paused = FALSE]

Quit ==
    /\ ~s.quitting
    /\ s' = [s EXCEPT !.quitting = TRUE, !.paused = FALSE,
                        !.passes = [id \in PassIDs |-> IF id \in Active THEN "cancelled" ELSE s.passes[id]]]

Next == (\E reason \in {"manual", "publisher"} : Request(reason)) \/ RemovePhone \/ Begin \/ BackoffCompletes \/ Quit \/
        (\E id \in PassIDs : LoadTargets(id) \/ DispatchSignals(id) \/ Complete(id) \/ Failure(id))
Spec == Init /\ [][Next]_s

DispatchedPassSignalsRootAndWorkingSet ==
    \A id \in PassIDs : s.sent[id] # {} => Required \subseteq s.sent[id] /\ s.sent[id] = s.loaded[id]
LoadFailureSendsNoSignals == \A id \in PassIDs : s.passes[id] = "loadError" => s.sent[id] = {}
OnlyOneRefreshPassIsInFlight == Cardinality(Active) <= 1

NoManualVisitedFolderSignal ==
    ~("manual" \in s.reasons /\ \E id \in PassIDs : "visited" \in s.sent[id])
NoCoalescedRefresh ==
    ~(s.coalesced /\ s.queued /\ Cardinality(Active) = 1 /\
      \E id \in Active : s.passes[id] = "signalling")
NoRetryAfterTransientSignalFailure == ~(s.passes[1] = "signalError" /\ s.sent[2] # {})
NoRetryAfterStoreFailureBeforeDispatch == ~(s.passes[1] = "loadError" /\ s.sent[1] = {} /\ s.sent[2] # {})
====
