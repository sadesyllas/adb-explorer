---- MODULE RenameMove ----
EXTENDS Naturals

VARIABLE s
OriginalID == "originalFolderID"
ReplacementID == "replacementFolderID"
ChildID == "visitedChildID"
ReplacementChildID == "replacementChildID"
WorkingAt(id, path) == [id |-> id, path |-> path]

Init ==
    \E scope \in {"writableMount", "crossFilesystem", "protected"}, kind \in {"file", "directory"} :
        s = [scope |-> scope, kind |-> kind, phase |-> "check", source |-> "original", dest |-> "absent",
             saved |-> FALSE, moved |-> FALSE, competingLost |-> FALSE, attempts |-> 1, lost |-> FALSE,
             reload |-> FALSE, sourceFirst |-> "none", lookupRetired |-> FALSE, replacementObserved |-> FALSE, replacementObservedAfterReload |-> FALSE, detached |-> FALSE,
             canList |-> TRUE, sawDenied |-> FALSE, deniedCallback |-> FALSE, restored |-> FALSE, child |-> "eligible",
             accessProof |-> "none", identityProof |-> "none", childProof |-> "none",
             sourceIDs |-> {OriginalID}, destIDs |-> {}, returnedID |-> "none",
             working |-> IF kind = "directory" THEN {WorkingAt(ChildID, "source")} ELSE {},
             channel |-> "callback"]

CompetingCreation ==
    /\ s.phase \in {"check", "vacantAtShell", "vacantAtToybox"} /\ s.dest = "absent"
    /\ s' = [s EXCEPT !.dest = "competitor"]

CheckScopeAndDestination ==
    /\ s.phase = "check"
    /\ s' = [s EXCEPT !.phase = CASE s.scope # "writableMount" -> "refused"
                                    [] s.source = "replacement" /\ ~s.detached -> "identityError"
                                    [] s.source # "original" /\ s.saved -> "verify"
                                    [] s.dest # "absent" -> "collision"
                                    [] OTHER -> "vacantAtShell",
                       !.saved = @ \/ (s.scope = "writableMount" /\ s.dest = "absent")]

ToyboxCheck ==
    /\ s.phase = "vacantAtShell"
    /\ s' = [s EXCEPT !.phase = IF s.dest = "absent" THEN "vacantAtToybox" ELSE "collision"]

RenameExact ==
    /\ s.phase = "vacantAtToybox"
    /\ s' = [s EXCEPT !.phase = "remoteReply", !.source = "absent", !.dest = "original",
                       !.moved = TRUE, !.competingLost = s.dest = "competitor"]

ReceiveReply ==
    /\ s.phase = "remoteReply"
    /\ s' = [s EXCEPT !.phase = "verify"]

LoseReply ==
    /\ s.phase = "remoteReply" /\ ~s.lost
    /\ s' = [s EXCEPT !.phase = "unconfirmed", !.lost = TRUE]

ReplaceOldName ==
    /\ s.lost /\ s.phase = "unconfirmed" /\ s.source = "absent"
    /\ s' = [s EXCEPT !.source = "replacement"]

ObserveSource(mode) ==
    /\ s.saved /\ s.lost /\ s.phase = "unconfirmed" /\ s.source # "original"
    /\ mode # "lookup" \/ s.source = "absent"
    /\ s.sourceFirst = "none" \/ (mode = "refresh" /\ s.source = "replacement" /\ ~s.replacementObserved)
    /\ s' = [s EXCEPT !.sourceFirst = mode, !.detached = TRUE,
                       !.lookupRetired = @ \/ mode = "lookup",
                       !.replacementObserved = mode = "refresh" /\ s.source = "replacement",
                       !.replacementObservedAfterReload = s.reload /\ mode = "refresh" /\ s.source = "replacement",
                       !.sourceIDs = IF mode = "refresh" /\ s.source = "replacement" THEN {ReplacementID} ELSE {},
                       !.working = IF mode = "refresh" /\ s.source = "replacement" /\ s.kind = "directory"
                                   THEN {WorkingAt(ReplacementChildID, "source")} ELSE {}]

Relaunch ==
    /\ s.lost /\ ~s.reload /\ s.phase \in {"unconfirmed", "accessError"}
    /\ s' = [s EXCEPT !.reload = TRUE]

ReplaceMovedTarget ==
    /\ s.lost /\ s.phase = "unconfirmed" /\ s.dest = "original"
    /\ s' = [s EXCEPT !.dest = "replacement"]

DenyDestination ==
    /\ s.kind = "directory" /\ s.moved /\ s.canList /\ ~s.sawDenied /\ ~s.restored
    /\ s.phase \in {"remoteReply", "unconfirmed", "verify"}
    /\ s' = [s EXCEPT !.canList = FALSE]

RestoreDestination ==
    /\ s.phase = "accessError" /\ ~s.canList
    /\ s' = [s EXCEPT !.canList = TRUE, !.restored = TRUE]

ChangeDetachedChild(kind) ==
    /\ s.detached /\ s.kind = "directory" /\ s.child = "eligible" /\ s.phase \in {"unconfirmed", "verify"}
    /\ s' = [s EXCEPT !.child = kind]

Retry ==
    /\ s.phase \in {"unconfirmed", "accessError"} /\ s.attempts < 3
    /\ s' = [s EXCEPT !.phase = "check", !.attempts = @ + 1, !.channel = "callback"]

ReconcileListing ==
    /\ s.phase \in {"unconfirmed", "accessError"} /\ s.saved /\ s.detached
    /\ s' = [s EXCEPT !.phase = "verify", !.channel = "listing"]

CheckTarget ==
    /\ s.phase = "verify"
    /\ LET observed == IF s.dest = "original" THEN "originalInode" ELSE "unverified"
           readable == s.kind = "file" \/ s.canList
       IN s' = [s EXCEPT !.phase = CASE observed # "originalInode" -> "identityError"
                                      [] ~readable -> "accessError"
                                      [] OTHER -> "observed",
                         !.identityProof = observed,
                         !.accessProof = IF readable THEN "eligible" ELSE "denied",
                         !.sawDenied = @ \/ ~readable,
                         !.deniedCallback = @ \/ (~readable /\ s.channel = "callback"),
                         !.childProof = CASE s.kind = "file" \/ ~readable -> "none"
                                          [] ~s.detached -> "cached"
                                          [] OTHER -> s.child]

PublishMove ==
    /\ s.phase = "observed"
    /\ LET sourceRows == s.sourceIDs \ {OriginalID}
           keepChild == s.childProof \in {"eligible", "cached"}
           working == s.working \ {WorkingAt(ChildID, "source")}
       IN s' = [s EXCEPT !.phase = "published", !.saved = FALSE, !.sourceIDs = sourceRows,
                         !.destIDs = {OriginalID}, !.returnedID = IF s.channel = "callback" THEN OriginalID ELSE "none",
                         !.working = IF keepChild THEN working \cup {WorkingAt(ChildID, "destination")} ELSE working]

Next == CompetingCreation \/ CheckScopeAndDestination \/ ToyboxCheck \/ RenameExact \/ ReceiveReply \/ LoseReply \/
        ReplaceOldName \/ ReplaceMovedTarget \/ (\E mode \in {"lookup", "refresh"} : ObserveSource(mode)) \/ Relaunch \/ DenyDestination \/
        RestoreDestination \/ (\E kind \in {"inaccessible", "differentChild"} : ChangeDetachedChild(kind)) \/
        Retry \/ ReconcileListing \/ CheckTarget \/ PublishMove
Spec == Init /\ [][Next]_s

ConfirmedMoveRetainsIdentityAtExactTarget ==
    s.phase = "published" =>
        /\ s.moved /\ s.dest = "original" /\ s.destIDs = {OriginalID} /\
           OriginalID \notin s.sourceIDs /\ s.identityProof = "originalInode"
        /\ s.channel = "callback" => s.returnedID = OriginalID
MovedDirectoryPublicationRequiresListAccess == s.kind = "directory" /\ s.phase = "published" => s.accessProof = "eligible"
RecoveryReattachesOnlyEligibleVisitedChild ==
    s.kind = "directory" /\ s.detached /\ s.phase = "published" =>
        (WorkingAt(ChildID, "destination") \in s.working) = (s.childProof = "eligible")
SourceReplacementKeepsIndependentIdentities ==
    s.replacementObserved /\ s.phase = "published" =>
        /\ s.sourceIDs = {ReplacementID}
        /\ s.kind = "directory" => WorkingAt(ReplacementChildID, "source") \in s.working
ProhibitedScopeNeverMoves == s.scope # "writableMount" => s.source = "original"
ObservedCollisionPreservesBoth == s.phase = "collision" /\ ~s.moved => s.source = "original" /\ s.dest = "competitor"
PreserveEveryCompetingDestination == ~s.competingLost

NoConfirmedReplay == ~(s.reload /\ s.lost /\ s.phase = "published" /\ s.attempts > 1)
NoObservedCollision == s.phase # "collision"
NoCrossFilesystemRefusal == ~(s.scope = "crossFilesystem" /\ s.phase = "refused")
NoDeniedDirectoryReplay == ~(s.reload /\ s.lost /\ s.attempts = 2 /\ s.phase = "accessError")
NoDirectoryReplayAfterAccessReturns ==
    ~(s.reload /\ s.lost /\ s.deniedCallback /\ s.restored /\ s.attempts = 3 /\ s.phase = "published" /\ s.returnedID = OriginalID)
NoSourceFirstReparentRecovery ==
    ~(s.reload /\ s.lost /\ s.sourceFirst = "refresh" /\ s.phase = "published" /\ s.channel = "listing")
NoVisitedChildRecoveredAlongsideReplacement ==
    ~(s.reload /\ s.lost /\ s.lookupRetired /\ s.replacementObservedAfterReload /\ s.phase = "published" /\ s.channel = "listing" /\ s.sourceIDs = {ReplacementID} /\
      {WorkingAt(ChildID, "destination"), WorkingAt(ReplacementChildID, "source")} \subseteq s.working)
NoIneligibleChildRemovedFromWorkingSet ==
    ~(s.lost /\ s.lookupRetired /\ s.phase = "published" /\ s.childProof = "inaccessible" /\
      WorkingAt(ChildID, "destination") \notin s.working)
NoWrongDestinationIdentityRefused ==
    ~(s.reload /\ s.lost /\ s.dest = "replacement" /\ s.phase = "identityError")
====
