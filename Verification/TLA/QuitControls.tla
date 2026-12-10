---- MODULE QuitControls ----
EXTENDS Naturals

VARIABLE s
Listeners == {"A1", "A2", "B1", "new"}
Init == \E standalone \in BOOLEAN :
    s = [present |-> {"A1", "B1"}, listed |-> IF standalone THEN {} ELSE {"A1", "B1"}, approved |-> {}, stopped |-> {},
         phase |-> IF standalone THEN "draining" ELSE "running", route |-> IF standalone THEN "installer" ELSE "none",
         choice |-> FALSE, standalone |-> standalone, pending |-> ~standalone,
         domain |-> TRUE, login |-> TRUE, removed |-> FALSE, preserve |-> FALSE,
         recovery |-> "none", reveal |-> FALSE, changed |-> FALSE, failed |-> FALSE,
         reused |-> FALSE, resetFromChecked |-> FALSE]

Choose ==
    /\ s.phase \in {"running", "failed"}
    /\ s' = [s EXCEPT !.choice = ~@]
BeginQuit(route) ==
    /\ s.phase \in {"running", "failed"}
    /\ s' = [s EXCEPT !.route = route, !.phase = "draining", !.approved = IF s.choice THEN s.listed ELSE {}]
CompletePendingRegistration ==
    /\ s.pending /\ s.phase \in {"running", "draining"}
    /\ s' = [s EXCEPT !.pending = FALSE, !.domain = TRUE]
ChangeListeners ==
    /\ ~s.changed /\ s.phase # "quit"
    /\ s' = [s EXCEPT !.present = (@ \ {"A1"}) \cup {"A2", "new"}, !.changed = TRUE]
Drain ==
    /\ s.phase = "draining" /\ ~s.pending
    /\ s' = [s EXCEPT !.phase = "login"]
OffboardingFailure ==
    /\ s.phase \in {"login", "remove"} /\ ~s.failed
    /\ s' = [s EXCEPT !.phase = "failed", !.failed = TRUE]
ClearLogin ==
    /\ s.phase = "login"
    /\ s' = [s EXCEPT !.login = FALSE, !.phase = "remove"]
RemoveOwnedDomain ==
    /\ s.phase = "remove"
    /\ s' = [s EXCEPT !.domain = FALSE, !.removed = s.domain,
                       !.preserve = s.domain, !.phase = IF s.domain THEN "assessRecovery" ELSE "stopping"]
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
                       !.phase = IF standalone THEN "draining" ELSE "running", !.choice = FALSE,
                       !.route = IF standalone THEN "installer" ELSE "none", !.standalone = standalone,
                       !.approved = {}, !.stopped = {}, !.failed = FALSE, !.removed = FALSE, !.preserve = FALSE,
                       !.recovery = "none", !.reveal = FALSE,
                       !.listed = IF standalone THEN {} ELSE s.present, !.pending = ~standalone]
Next == Choose \/ (\E r \in {"quit", "nativeQuit"} : BeginQuit(r)) \/
        CompletePendingRegistration \/ ChangeListeners \/ Drain \/ OffboardingFailure \/ ClearLogin \/
        RemoveOwnedDomain \/ (\E result \in {"none", "available", "absent", "unverified"} : AssessRecovery(result)) \/
        (\E l \in Listeners : StopNext(l)) \/ Terminate \/ (\E c \in BOOLEAN : Relaunch(c))
Spec == Init /\ [][Next]_s

OnlySelectedQuitStopsExactListeners ==
    /\ s.stopped \subseteq s.approved \cap s.listed
    /\ s.stopped # {} => s.choice /\ s.phase \in {"stopping", "quit"}
CleanupStopsOnlyAfterRemoval ==
    /\ s.phase \in {"stopping", "quit"} => ~s.pending /\ ~s.login /\ ~s.domain
    /\ s.phase \notin {"stopping", "quit"} => s.stopped = {}
    /\ s.removed => s.preserve
OnlyInspectableRecoveryOffersFinder ==
    s.reveal => s.recovery = "available" /\ s.removed /\ s.preserve
NoUncheckedOrdinaryQuit == ~(s.phase = "quit" /\ s.route = "quit" /\ ~s.choice /\ s.stopped = {} /\ s.removed)
NoCheckedNativeQuit == ~(s.phase = "quit" /\ s.route = "nativeQuit" /\ s.choice /\ s.stopped # {})
NoUncheckedCleanup == ~(s.phase = "quit" /\ s.route = "installer" /\ ~s.choice /\ s.removed /\ s.stopped = {})
NoCheckedCleanupAfterReplacement ==
    ~(s.phase = "quit" /\ s.choice /\ s.changed /\ s.stopped = {"B1"} /\ "A2" \in s.present)
NoCleanupRetry == ~(s.phase = "quit" /\ s.failed /\ s.removed)
NoSecondCleanup ==
    ~(s.phase = "quit" /\ s.reused /\ s.standalone /\ ~s.removed /\ ~s.pending)
NoFreshLaunchResetsChoice == ~(s.resetFromChecked /\ s.phase = "running" /\ ~s.choice)
NoAbsentRecoveryPath == ~(s.recovery = "absent" /\ s.removed /\ ~s.reveal)
NoUnverifiedRecoveryPath == ~(s.recovery = "unverified" /\ s.removed /\ ~s.reveal)
NoAvailableRecoveryPath == ~(s.recovery = "available" /\ s.removed /\ s.reveal)
====
