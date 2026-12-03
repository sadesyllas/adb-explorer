---- MODULE FileImport ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Methods == {"link", "exclusive", "unsupported"}
Init == \E method \in Methods, length \in 0..2 :
    s = [method |-> method, length |-> length, stage |-> "none", sent |-> 0,
         dest |-> "absent", copied |-> 0, phase |-> "reserve", foreign |-> FALSE, cleaned |-> FALSE]
Reserve ==
    /\ s.phase = "reserve"
    /\ s' = [s EXCEPT !.stage = "owned", !.phase = IF s.method = "unsupported" THEN "unsupported" ELSE "send"]
StageByte ==
    /\ s.phase = "send" /\ s.sent < s.length
    /\ s' = [s EXCEPT !.sent = @ + 1]
StageComplete ==
    /\ s.phase = "send" /\ s.sent = s.length
    /\ s' = [s EXCEPT !.phase = "publish"]
CompetingCreation ==
    /\ s.phase \in {"reserve", "send", "publish"} /\ s.dest = "absent"
    /\ s' = [s EXCEPT !.dest = "competitor", !.foreign = TRUE]
Install ==
    /\ s.phase = "publish"
    /\ s' = IF s.dest # "absent"
            THEN [s EXCEPT !.phase = "collision"]
            ELSE IF s.method = "link"
                 THEN [s EXCEPT !.dest = "complete", !.phase = "waiting", !.copied = s.length]
                 ELSE [s EXCEPT !.dest = "partial", !.phase = "copy"]
CopyByte ==
    /\ s.phase = "copy" /\ s.copied < s.length
    /\ s' = [s EXCEPT !.copied = @ + 1]
CopyComplete ==
    /\ s.phase = "copy" /\ s.copied = s.length
    /\ s' = [s EXCEPT !.dest = "complete", !.phase = "waiting"]
Acknowledge ==
    /\ s.phase = "waiting" /\ s' = [s EXCEPT !.phase = "success"]
Interrupt ==
    /\ s.phase \in {"send", "publish", "copy", "waiting"}
    /\ s' = [s EXCEPT !.phase = IF @ = "waiting" THEN "unconfirmed" ELSE "interrupted"]
Clean ==
    /\ s.stage = "owned" /\ s.phase \in {"unsupported", "success", "interrupted", "unconfirmed", "collision"}
    /\ s' = [s EXCEPT !.stage = "none", !.cleaned = TRUE]
Next == Reserve \/ StageByte \/ StageComplete \/ CompetingCreation \/ Install \/ CopyByte \/ CopyComplete \/
        Acknowledge \/ Interrupt \/ Clean
Spec == Init /\ [][Next]_s
CompetitorPreserved == s.foreign => s.dest = "competitor"
SuccessRequiresCompletedBytes == s.phase = "success" => s.dest = "complete" /\ s.copied = s.sent /\ s.sent = s.length
UnsupportedCreatesNoDestination == s.method = "unsupported" => s.dest \in {"absent", "competitor"}
NoCompletedLink == ~(s.phase = "success" /\ s.method = "link")
NoCompletedExclusiveCopy == ~(s.phase = "success" /\ s.method = "exclusive")
NoPartialExclusiveCopy == ~(s.phase = "interrupted" /\ s.copied > 0 /\ s.dest = "partial" /\ s.cleaned)
NoCompetitorCollision == s.phase # "collision"
NoUnsupportedImport == ~(s.phase = "unsupported" /\ s.cleaned)
NoUnconfirmedPublication == s.phase # "unconfirmed"
====
