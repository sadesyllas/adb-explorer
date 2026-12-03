---- MODULE QuitControls ----
EXTENDS Naturals

VARIABLE s
Listeners == {"A1", "A2", "B1", "new"}
Init == \E launch \in {"ordinary", "earlyCleanupURL", "standalone"} :
    s = [present |-> {"A1", "B1"}, listed |-> {"A1", "B1"}, approved |-> {}, stopped |-> {},
         phase |-> IF launch = "ordinary" THEN "running" ELSE "confirming", route |-> "none", choice |-> FALSE,
         standalone |-> (launch = "standalone"), restarts |-> (launch = "ordinary"), pending |-> (launch = "ordinary"),
         deferred |-> (launch = "earlyCleanupURL"), resumedAfterCancel |-> FALSE,
         domain |-> TRUE, login |-> TRUE, removed |-> FALSE, preserve |-> FALSE,
         recovery |-> "none", reveal |-> FALSE,
         changed |-> FALSE, failed |-> FALSE, canceled |-> FALSE,
         reused |-> FALSE, resetFromChecked |-> FALSE]

Choose ==
    /\ s.phase \in {"running", "failed"}
    /\ s' = [s EXCEPT !.choice = ~@]
RequestCleanup ==
    /\ s.phase \in {"running", "failed"}
    /\ s' = [s EXCEPT !.phase = "confirming"]
Cancel ==
    /\ s.phase = "confirming"
    /\ s' = [s EXCEPT !.phase = IF s.standalone /\ ~s.failed THEN "quit"
                               ELSE IF s.failed THEN "failed" ELSE "running",
                       !.canceled = TRUE, !.resumedAfterCancel = s.deferred, !.deferred = FALSE,
                       !.pending = s.pending \/ s.deferred, !.restarts = s.restarts \/ s.deferred]
BeginQuit(route) ==
    /\ IF route = "unregister" THEN s.phase = "confirming" ELSE s.phase \in {"running", "failed"}
    /\ s' = [s EXCEPT !.route = route, !.phase = "draining", !.restarts = FALSE, !.canceled = FALSE, !.deferred = FALSE,
                       !.approved = IF route # "unregister" /\ s.choice THEN s.listed ELSE {}]
CompletePendingRegistration ==
    /\ s.pending /\ s.phase \in {"running", "confirming", "draining"}
    /\ s' = [s EXCEPT !.pending = FALSE, !.domain = TRUE]
ChangeListeners ==
    /\ ~s.changed /\ s.phase # "quit"
    /\ s' = [s EXCEPT !.present = (@ \ {"A1"}) \cup {"A2", "new"}, !.changed = TRUE]
Drain ==
    /\ s.phase = "draining" /\ ~s.pending
    /\ s' = [s EXCEPT !.phase = IF s.route = "unregister" THEN "login" ELSE "stopping"]
OffboardingFailure ==
    /\ s.phase \in {"login", "remove"} /\ ~s.failed
    /\ s' = [s EXCEPT !.phase = "failed", !.failed = TRUE]
ClearLogin ==
    /\ s.phase = "login"
    /\ s' = [s EXCEPT !.login = FALSE, !.phase = "remove"]
RemoveOwnedDomain ==
    /\ s.phase = "remove"
    /\ s' = [s EXCEPT !.domain = FALSE, !.removed = s.domain,
                       !.preserve = s.domain, !.phase = IF s.domain THEN "assessRecovery" ELSE "stopping",
                       !.approved = IF s.choice THEN s.listed ELSE {}]
AssessRecovery(result) ==
    /\ s.phase = "assessRecovery"
    /\ s' = [s EXCEPT !.recovery = result, !.reveal = (result = "available"), !.phase = "stopping"]
StopNext(listener) ==
    /\ s.phase = "stopping" /\ listener \in s.present \cap s.approved
    /\ s' = [s EXCEPT !.stopped = @ \cup {listener}, !.present = @ \ {listener}]
Terminate ==
    /\ s.phase = "stopping" /\ s.present \cap s.approved = {}
    /\ s' = [s EXCEPT !.phase = "quit"]
Relaunch(standalone) ==
    /\ s.phase = "quit" /\ ~s.reused
    /\ s' = [s EXCEPT !.reused = TRUE, !.resetFromChecked = s.choice,
                       !.phase = IF standalone THEN "confirming" ELSE "running", !.choice = FALSE,
                       !.route = "none", !.standalone = standalone, !.approved = {}, !.stopped = {},
                       !.failed = FALSE, !.canceled = FALSE, !.removed = FALSE, !.preserve = FALSE,
                       !.recovery = "none", !.reveal = FALSE, !.deferred = FALSE, !.resumedAfterCancel = FALSE,
                       !.restarts = ~standalone, !.listed = s.present, !.pending = ~standalone]
Next == Choose \/ RequestCleanup \/ Cancel \/
        (\E r \in {"quit", "nativeQuit", "unregister"} : BeginQuit(r)) \/
        CompletePendingRegistration \/ ChangeListeners \/ Drain \/ OffboardingFailure \/ ClearLogin \/
        RemoveOwnedDomain \/ (\E result \in {"none", "available", "absent", "unverified"} : AssessRecovery(result)) \/
        (\E l \in Listeners : StopNext(l)) \/ Terminate \/ (\E c \in BOOLEAN : Relaunch(c))
Spec == Init /\ [][Next]_s

OnlySelectedQuitStopsExactListeners ==
    /\ s.stopped \subseteq s.approved \cap s.listed
    /\ s.stopped # {} => s.choice /\ ~s.restarts /\ s.phase \in {"stopping", "quit"}
CleanupStopsOnlyAfterRemoval ==
    /\ s.route = "unregister" /\ s.phase \in {"stopping", "quit"} => ~s.pending /\ ~s.login /\ ~s.domain
    /\ s.route = "unregister" /\ s.phase \notin {"stopping", "quit"} => s.stopped = {}
    /\ s.removed => s.preserve
OrdinaryQuitCannotRemoveDomain ==
    s.route \in {"quit", "nativeQuit"} => ~s.removed
EarlyCancellationResumesAnOrdinaryLaunch ==
    s.resumedAfterCancel /\ s.canceled /\ s.phase = "running" => ~s.standalone /\ s.restarts /\ s.domain
OnlyInspectableRecoveryOffersFinder ==
    s.reveal => s.recovery = "available" /\ s.removed /\ s.preserve
NoUncheckedOrdinaryQuit == ~(s.phase = "quit" /\ s.route = "quit" /\ ~s.choice /\ s.stopped = {} /\ s.domain)
NoCheckedNativeQuit == ~(s.phase = "quit" /\ s.route = "nativeQuit" /\ s.choice /\ s.stopped # {})
NoUncheckedCleanup == ~(s.phase = "quit" /\ s.route = "unregister" /\ ~s.choice /\ s.removed /\ s.stopped = {})
NoCheckedCleanupAfterReplacement ==
    ~(s.phase = "quit" /\ s.route = "unregister" /\ s.choice /\ s.changed /\ s.stopped = {"B1"} /\ "A2" \in s.present)
NoCleanupRetry == ~(s.phase = "quit" /\ s.route = "unregister" /\ s.failed /\ s.removed)
NoCanceledCleanup ==
    ~(s.phase = "running" /\ s.canceled /\ s.choice /\ s.login /\ s.domain /\ s.stopped = {})
NoSecondCleanup ==
    ~(s.phase = "quit" /\ s.route = "unregister" /\ s.reused /\ s.standalone /\ ~s.removed /\ ~s.pending)
NoFreshLaunchResetsChoice == ~(s.resetFromChecked /\ s.phase = "running" /\ ~s.choice)
NoEarlyCancellationResumesStartup ==
    ~(s.resumedAfterCancel /\ s.phase = "running" /\ s.pending)
NoStandaloneCancellation == ~(s.canceled /\ s.standalone /\ s.phase = "quit" /\ s.domain /\ s.stopped = {})
NoAbsentRecoveryPath == ~(s.recovery = "absent" /\ s.removed /\ ~s.reveal)
NoUnverifiedRecoveryPath == ~(s.recovery = "unverified" /\ s.removed /\ ~s.reveal)
NoAvailableRecoveryPath == ~(s.recovery = "available" /\ s.removed /\ s.reveal)
====
