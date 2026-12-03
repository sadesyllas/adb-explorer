---- MODULE FolderCreation ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Targets == {"absent", "directory", "file"}
Init == \E kind \in Targets, writable \in BOOLEAN :
    s = [target |-> kind, writable |-> writable, phase |-> "pending", made |-> FALSE,
         observed |-> "none", id |-> "none"]
CheckScope ==
    /\ s.phase = "pending"
    /\ s' = [s EXCEPT !.phase = IF s.writable THEN "checked" ELSE "denied"]
LateCreation ==
    /\ s.phase = "checked" /\ s.target = "absent"
    /\ s' = [s EXCEPT !.target = "file"]
MakeDirectory ==
    /\ s.phase = "checked"
    /\ s' = [s EXCEPT !.phase = IF s.target = "absent" THEN "waitingReply" ELSE "collision",
                       !.made = s.target = "absent",
                       !.target = IF s.target = "absent" THEN "directory" ELSE @]
ReceiveExit ==
    /\ s.phase = "waitingReply"
    /\ s' = [s EXCEPT !.phase = "confirmed", !.observed = s.target]
LostExit == /\ s.phase = "waitingReply" /\ s' = [s EXCEPT !.phase = "unconfirmed"]
Publish ==
    /\ s.phase = "confirmed"
    /\ s' = [s EXCEPT !.phase = "success", !.id = "entryID"]
Next == CheckScope \/ LateCreation \/ MakeDirectory \/ ReceiveExit \/ LostExit \/ Publish
Spec == Init /\ [][Next]_s
PublishedCreationHasConfirmedDirectory == s.id # "none" => s.made /\ s.observed = "directory" /\ s.writable
ACompetingNameSurvives == s.phase = "collision" => ~s.made /\ s.target \in {"file", "directory"}
NoFolderPublished == s.id = "none"
NoLostExit == s.phase # "unconfirmed"
NoCollision == s.phase # "collision"
====
