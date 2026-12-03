---- MODULE CombinedEdit ----
EXTENDS Naturals

VARIABLE s

Init ==
    s = [phase |-> "move", selected |-> "originalEndpoint", bound |-> "originalEndpoint", successor |-> "unknown",
         path |-> "source", entryID |-> "originalID", dest |-> "absent", observedVersion |-> "base",
         problem |-> "none", plan |-> "both", attempt |-> 1, moveCount |-> 0, verifiedMove |-> FALSE,
         writingTo |-> "none", writes |-> {}, outcome |-> "none", pending |-> "none",
         partialLocation |-> "none", signaled |-> {}, otherPeer |-> "otherBytes"]

CompetingTarget ==
    /\ s.phase = "move" /\ s.dest = "absent" /\ s.path = "source"
    /\ s' = [s EXCEPT !.dest = "competitor"]

ChangeVersion ==
    /\ s.phase \in {"move", "readyForSave"} /\ s.observedVersion = "base"
    /\ s' = [s EXCEPT !.observedVersion = "phoneEdit",
                       !.dest = IF s.path = "destination" THEN "phoneEdit" ELSE @]

SelectOtherEndpoint ==
    /\ s.selected = "originalEndpoint"
    /\ s' = [s EXCEPT !.selected = "otherEndpoint"]

ObserveSuccessor(proof) ==
    /\ s.selected = "otherEndpoint" /\ s.successor = "unknown"
    /\ s' = [s EXCEPT !.successor = proof]

RoutesToOriginalPhone ==
    s.selected = s.bound /\ (s.bound = "originalEndpoint" \/ s.successor = "originalPhone")

MoveDecision ==
    /\ s.phase = "move"
    /\ LET error == CASE ~RoutesToOriginalPhone -> "endpoint"
                        [] s.observedVersion # "base" -> "conflict"
                        [] s.dest = "competitor" -> "collision"
                        [] OTHER -> "none"
       IN s' = IF error # "none"
               THEN [s EXCEPT !.phase = "done", !.problem = error, !.outcome = "moveRejected"]
               ELSE IF s.path = "source"
                    THEN [s EXCEPT !.phase = "moveReply", !.path = "destination", !.dest = "base",
                                    !.moveCount = @ + 1]
                    ELSE [s EXCEPT !.phase = "moveReply"]

ConfirmMove ==
    /\ s.phase = "moveReply"
    /\ s' = [s EXCEPT !.phase = "readyForSave", !.verifiedMove = TRUE]

StartSave ==
    /\ s.phase = "readyForSave"
    /\ LET error == CASE ~RoutesToOriginalPhone -> "endpoint"
                        [] s.observedVersion # "base" \/ s.path # "destination" -> "conflict"
                        [] OTHER -> "none"
       IN s' = IF error # "none"
               THEN [s EXCEPT !.phase = "saveFailed", !.problem = error]
               ELSE [s EXCEPT !.phase = "staging", !.writingTo = s.bound]

StageOrPublicationFails ==
    /\ s.phase \in {"staging", "waitingReply"}
    /\ s' = [s EXCEPT !.phase = "saveFailed", !.problem = IF s.phase = "staging" THEN "interrupted" ELSE "unconfirmed"]

Publish ==
    /\ s.phase = "staging" /\ RoutesToOriginalPhone
    /\ s' = [s EXCEPT !.phase = "waitingReply", !.dest = "macEdit",
                       !.observedVersion = "savedVersion",
                       !.writes = @ \cup {[server |-> s.writingTo, bound |-> s.bound, path |-> s.path,
                                         attempt |-> s.attempt]}]

Confirm ==
    /\ s.phase = "waitingReply"
    /\ s' = [s EXCEPT !.phase = "done", !.outcome = "saved",
                       !.pending = "none", !.partialLocation = "none",
                       !.signaled = {"source", "destination", "workingSet"}]

PartialCallback ==
    /\ s.phase = "saveFailed"
    /\ s' = [s EXCEPT !.phase = "done",
                       !.outcome = IF s.plan = "both" THEN "partial" ELSE "contentsRejected",
                       !.pending = "contents",
                       !.partialLocation = IF s.plan = "both" THEN s.path ELSE "none",
                       !.signaled = IF s.plan = "both" THEN {"source", "destination", "workingSet"} ELSE @]

Replay(plan) ==
    /\ s.phase = "done" /\ s.outcome = "partial" /\ s.attempt = 1
    /\ (s.selected = "originalEndpoint" \/ s.successor = "originalPhone")
    /\ s' = [s EXCEPT !.bound = s.selected, !.phase = IF plan = "both" THEN "move" ELSE "readyForSave",
                       !.attempt = 2, !.plan = plan, !.outcome = "none", !.problem = "none",
                       !.pending = "none", !.partialLocation = "none", !.writingTo = "none"]

RefuseUnverifiedReplay ==
    /\ s.phase = "done" /\ s.outcome = "partial" /\ s.attempt = 1
    /\ s.selected = "otherEndpoint" /\ s.successor # "originalPhone"
    /\ s' = [s EXCEPT !.outcome = "retryRefused", !.attempt = 2]

Next == CompetingTarget \/ ChangeVersion \/ SelectOtherEndpoint \/
        (\E proof \in {"originalPhone", "unrelatedPhone"} : ObserveSuccessor(proof)) \/
        MoveDecision \/ ConfirmMove \/ StartSave \/
        StageOrPublicationFails \/ Publish \/ Confirm \/ PartialCallback \/
        (\E plan \in {"both", "contents"} : Replay(plan)) \/ RefuseUnverifiedReplay
Spec == Init /\ [][Next]_s

OnlyConfirmedTargetOnBoundEndpointReceivesBytes ==
    /\ \A write \in s.writes :
        /\ write.path = "destination" /\ write.server = write.bound
        /\ write.server = "otherEndpoint" => write.attempt = 2 /\ s.successor = "originalPhone"
    /\ s.writes # {} => s.verifiedMove /\ s.entryID = "originalID" /\ s.otherPeer = "otherBytes"

PartialMoveReportsOnlyContentsPending ==
    s.outcome = "partial" =>
        s.verifiedMove /\ s.moveCount = 1 /\ s.partialLocation = "destination" /\
        s.pending = "contents" /\ s.signaled = {"source", "destination", "workingSet"}

ObservedCollisionKeepsBothItemsAndSendsNoBytes ==
    s.outcome = "moveRejected" /\ s.problem = "collision" =>
        s.moveCount = 0 /\ s.path = "source" /\ s.dest = "competitor" /\ s.writes = {}

SuccessfulSaveRequiresEstablishedMove ==
    s.outcome = "saved" => s.verifiedMove /\ s.moveCount = 1 /\
        s.path = "destination" /\ s.dest = "macEdit" /\ s.pending = "none"

NoWrongEndpointPartialCallback == ~(s.outcome = "partial" /\ s.problem = "endpoint")
NoContentsOnlyRetry == ~(s.outcome = "saved" /\ s.attempt = 2 /\ s.plan = "contents")
NoFullShapeRetry == ~(s.outcome = "saved" /\ s.attempt = 2 /\ s.plan = "both")
NoCombinedCollision == ~(s.outcome = "moveRejected" /\ s.problem = "collision")
NoObservedPhoneEditAfterMove == ~(s.outcome = "partial" /\ s.problem = "conflict" /\ s.dest = "phoneEdit")
NoUnconfirmedPartialCommit == ~(s.outcome = "partial" /\ s.problem = "unconfirmed" /\ s.dest = "macEdit")
NoFreshRetryOnReconfirmedSecondEndpoint ==
    ~(s.selected = "otherEndpoint" /\ s.outcome = "saved" /\
      \E write \in s.writes : write.server = "otherEndpoint")
NoUnrelatedPhoneRetryRefused == ~(s.successor = "unrelatedPhone" /\ s.outcome = "retryRefused")
====
