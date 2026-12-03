----------------------------- MODULE M4Lookup ----------------------------
EXTENDS Integers

VARIABLES remote, cache, lookup
vars == <<remote, cache, lookup>>

Absent == 0
Old == 1
New == 2
NoValue == -1

Init ==
    /\ remote = Old
    /\ cache = [version |-> Old, lastListing |-> Old]
    /\ lookup = [phase |-> "resolve", sampled |-> NoValue, result |-> NoValue,
                  atCommit |-> NoValue, listedAtCommit |-> NoValue]

Terminal == lookup.phase = "returned"

Resolve ==
    /\ lookup.phase = "resolve"
    /\ lookup' = [lookup EXCEPT !.phase = IF cache.version = Absent THEN "absent" ELSE "stat"]
    /\ UNCHANGED <<remote, cache>>

CaptureStat ==
    /\ lookup.phase = "stat"
    /\ lookup' = [lookup EXCEPT !.phase = "commit", !.sampled = remote]
    /\ UNCHANGED <<remote, cache>>

ChangeFile ==
    /\ ~Terminal
    /\ \/ remote = Old /\ remote' = New
       \/ remote \in {Old, New} /\ remote' = Absent
    /\ UNCHANGED <<cache, lookup>>

PublishListing ==
    /\ ~Terminal
    /\ cache' = [version |-> remote, lastListing |-> remote]
    /\ cache' # cache
    /\ UNCHANGED <<remote, lookup>>

CommitLookup ==
    /\ lookup.phase = "commit"
    /\ LET result == IF cache.version = Absent THEN Absent ELSE lookup.sampled
       IN /\ cache' = [cache EXCEPT !.version = result]
          /\ lookup' = [lookup EXCEPT !.phase = "callback", !.result = result,
                         !.atCommit = cache.version, !.listedAtCommit = cache.lastListing]
    /\ UNCHANGED remote

ReturnLookup ==
    /\ lookup.phase \in {"callback", "absent"}
    /\ lookup' = [lookup EXCEPT !.phase = "returned",
                    !.result = IF lookup.phase = "absent" THEN Absent ELSE @]
    /\ UNCHANGED <<remote, cache>>

Next == Resolve \/ CaptureStat \/ ChangeFile \/ PublishListing \/ CommitLookup \/ ReturnLookup
        \/ (Terminal /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars

RetiredAtCommitStaysAbsent == lookup.atCommit = Absent => lookup.result = Absent
LookupDoesNotRegressCache == lookup.listedAtCommit = New /\ lookup.atCommit = New => lookup.result # Old
LookupReturnsLatestListing == lookup.phase = "returned" /\ cache.lastListing = New => lookup.result # Old
NoRetiredLookup == ~(lookup.phase = "returned" /\ lookup.sampled = Old /\ lookup.atCommit = Absent)

=============================================================================
