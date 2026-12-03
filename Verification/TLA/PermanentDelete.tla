---- MODULE PermanentDelete ----
EXTENDS Naturals

VARIABLE s
Protocols == {"legacyStat", "modernStat"}
Observation(kind, access, versionMatches) ==
    [kind |-> kind, access |-> access, versionMatches |-> versionMatches]

Init ==
    \E proto \in Protocols, scope \in {"root", "writable"}, kind \in {"file", "directory"}, recursive \in BOOLEAN :
        s = [protocol |-> proto, scope |-> scope, kind |-> kind, recursive |-> recursive,
             live |-> "original", access |-> TRUE, versionMatches |-> TRUE, visible |-> TRUE,
             saved |-> "none", observation |-> Observation("unsampled", FALSE, FALSE),
             phase |-> "idle", requests |-> 0, reload |-> FALSE, hide |-> FALSE,
             children |-> FALSE, removed |-> {}, lost |-> FALSE, confirmedBy |-> "none",
             recovery |-> "none"]

\* The matching identity is an inode pair when stat supplies it. With legacy
\* stat a same-name replacement can have exactly the saved metadata.
IdentityObservation ==
    CASE s.live = "absent" -> "absent"
      [] s.saved = "originalMetadata" -> "matchingMetadata"
      [] s.live = "original" -> "sameInode"
      [] OTHER -> "differentInode"

DenyAccess ==
    /\ s.kind = "directory" /\ s.live = "original" /\ s.access /\ ~s.hide /\ s.phase = "idle"
    /\ s' = [s EXCEPT !.access = FALSE]

HideByLookup ==
    /\ s.scope = "writable" /\ s.phase = "idle" /\ s.live = "original"
    /\ ~s.access /\ s.visible /\ ~s.hide
    /\ s' = [s EXCEPT !.visible = FALSE, !.hide = TRUE,
                       !.saved = IF s.protocol = "modernStat" THEN "originalInode" ELSE "originalMetadata"]

Relaunch ==
    /\ ~s.reload /\ (s.hide \/ s.lost) /\ s.phase \in {"idle", "unconfirmed"}
    /\ s' = [s EXCEPT !.reload = TRUE]

RestoreAccess ==
    /\ s.hide /\ s.live = "original" /\ ~s.access /\ s.phase = "idle"
    /\ s' = [s EXCEPT !.access = TRUE]

RewriteOriginal ==
    /\ s.hide /\ s.live = "original" /\ s.versionMatches /\ s.phase = "idle"
    /\ s' = [s EXCEPT !.versionMatches = FALSE]

ExternalRemoval ==
    /\ s.hide /\ s.live = "original" /\ s.phase = "idle"
    /\ s' = [s EXCEPT !.live = "absent", !.children = FALSE]

Replacement ==
    /\ s.live = "absent" /\ s.kind = "directory"
    /\ (s.hide /\ s.phase = "idle") \/ (s.lost /\ s.phase = "unconfirmed")
    /\ s' = [s EXCEPT !.live = "replacement", !.versionMatches = TRUE]

Request ==
    /\ s.phase \in {"idle", "unconfirmed"} /\ s.requests < 2
    /\ s' = [s EXCEPT !.requests = @ + 1,
                       !.saved = IF @ = "none" /\ s.scope = "writable"
                                  THEN IF s.protocol = "modernStat" THEN "originalInode" ELSE "originalMetadata"
                                  ELSE @,
                       !.phase = CASE s.scope = "root" -> "denied"
                                     [] ~s.visible -> "recover"
                                     [] OTHER -> "shell"]

InspectHidden ==
    /\ s.phase = "recover" /\ s.saved # "none"
    /\ s' = [s EXCEPT !.phase = "candidate",
                       !.observation = Observation(IdentityObservation, s.access, s.versionMatches)]

ResolveCandidate ==
    /\ s.phase = "candidate"
    /\ LET inferred == s.observation.kind
           gone == inferred \in {"absent", "differentInode"}
           restored == inferred = "sameInode" /\ s.observation.access
       IN s' = [s EXCEPT !.visible = restored,
                         !.phase = CASE gone -> "success"
                                      [] ~s.observation.access -> "noAccess"
                                      [] ~restored -> "unconfirmed"
                                      [] ~s.observation.versionMatches -> "deletionRejected"
                                      [] OTHER -> "shell",
                         !.confirmedBy = IF gone THEN inferred ELSE @,
                         !.recovery = IF restored THEN "restoredOriginal" ELSE "none"]

CheckShell ==
    /\ s.phase = "shell"
    /\ LET kind == IdentityObservation
       IN s' = [s EXCEPT !.phase = CASE kind = "absent" -> "reply"
                                     [] kind = "differentInode" \/ ~s.versionMatches -> "deletionRejected"
                                     [] OTHER -> "checked",
                         !.confirmedBy = IF kind = "absent" THEN "shellAbsent" ELSE @]

LateChild ==
    /\ s.kind = "directory" /\ s.phase \in {"idle", "checked"} /\ s.live = "original" /\ ~s.children
    /\ s' = [s EXCEPT !.children = TRUE]

RemoveAndCheckPath ==
    /\ s.phase = "checked"
    /\ s' = IF s.children /\ ~s.recursive THEN [s EXCEPT !.phase = "directoryNotEmpty"]
            ELSE [s EXCEPT !.phase = "reply", !.removed = @ \cup {s.live}, !.live = "absent",
                            !.children = FALSE, !.confirmedBy = "shellRemoved"]

LostReply ==
    /\ s.phase = "reply" /\ ~s.lost
    /\ s' = [s EXCEPT !.phase = "unconfirmed", !.lost = TRUE, !.confirmedBy = "none"]

Acknowledge ==
    /\ s.phase = "reply"
    /\ s' = [s EXCEPT !.phase = "success", !.visible = FALSE]

Next == DenyAccess \/ HideByLookup \/ Relaunch \/ RestoreAccess \/ RewriteOriginal \/ ExternalRemoval \/
        Replacement \/ Request \/ InspectHidden \/ ResolveCandidate \/ CheckShell \/ LateChild \/
        RemoveAndCheckPath \/ LostReply \/ Acknowledge
Spec == Init /\ [][Next]_s

SuccessfulDeletionRetiresTheOriginal ==
    s.phase = "success" =>
        /\ s.live # "original" /\ ~s.visible /\ s.confirmedBy # "none"
        /\ s.live = "replacement" => s.confirmedBy = "differentInode"
HiddenDenialIsNotProofOfRemoval ==
    s.phase = "noAccess" /\ s.live = "original" => ~s.visible /\ s.confirmedBy = "none"
RootAndModernReplacementPreserved ==
    /\ (s.scope = "root" => s.live = "original" /\ s.removed = {})
    /\ (s.protocol = "modernStat" => "replacement" \notin s.removed)
PreserveLegacyReplacement == "replacement" \notin s.removed

NoSuccessfulReplayAfterRelaunch == ~(s.reload /\ s.lost /\ s.requests = 2 /\ s.phase = "success")
NoRefusalOfNonemptyDirectory == ~(s.phase = "directoryNotEmpty" /\ s.children /\ ~s.recursive)
NoHiddenDenialAfterRelaunch == ~(s.reload /\ s.hide /\ s.live = "original" /\ s.phase = "noAccess")
NoHiddenOriginalResumedAfterRelaunch ==
    ~(s.reload /\ s.recovery = "restoredOriginal" /\ s.removed = {"original"} /\ s.phase = "success")
NoHiddenAbsenceConfirmedAfterRelaunch == ~(s.reload /\ s.hide /\ s.confirmedBy = "absent" /\ s.phase = "success")
NoModernReplacementPreservedAfterRelaunch ==
    ~(s.reload /\ s.hide /\ s.live = "replacement" /\ s.confirmedBy = "differentInode" /\ s.phase = "success")
NoRestoredStaleVersionRejected ==
    ~(s.reload /\ s.recovery = "restoredOriginal" /\ s.visible /\ s.phase = "deletionRejected")
====
