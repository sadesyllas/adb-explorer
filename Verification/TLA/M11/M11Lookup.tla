---------------------------- MODULE M11Lookup ----------------------------
EXTENDS Integers, Sequences

VARIABLES remote, restored, cache, lookup
vars == <<remote, restored, cache, lookup>>

Absent == 0
Old == 1
New == 2
ParentDenied == 3
DirectDenied == 4
DeniedDirectory == lookup.sampled \in {ParentDenied, DirectDenied}
NoValue == -1

Latest(history) == IF Len(history) = 0 THEN NoValue ELSE history[Len(history)]
Publish(history, value) == IF Latest(history) = value THEN history ELSE Append(history, value)
Retired(history, anchor) == \E index \in anchor..Len(history): history[index] = Absent

Init ==
    /\ remote = Old
    /\ restored = FALSE
    /\ \E initial \in {Old, New}:
          cache = [history |-> <<initial>>, lastListing |-> initial, listings |-> 0,
                   listedAccess |-> 0, probedAccess |-> 0]
    /\ lookup = [phase |-> "resolve", anchor |-> 0, sampled |-> NoValue,
                  listingsAtResolve |-> 0, listingsAtCapture |-> 0, listingsAtSelection |-> 0,
                  accessAtResolve |-> 0, accessAtCapture |-> 0, accessAtSelection |-> 0,
                  decision |-> "none", selected |-> NoValue, priorHistory |-> <<>>,
                  selectedHistory |-> <<>>]

Terminal == lookup.phase = "returned"

Resolve ==
    /\ lookup.phase = "resolve"
    /\ lookup' = IF Latest(cache.history) = Absent
                  THEN [lookup EXCEPT !.phase = "callback", !.selected = Absent, !.decision = "missing"]
                  ELSE [lookup EXCEPT !.phase = "sample", !.anchor = Len(cache.history),
                        !.listingsAtResolve = cache.listings, !.accessAtResolve = cache.listedAccess + cache.probedAccess]
    /\ UNCHANGED <<remote, restored, cache>>

CaptureObservation ==
    /\ lookup.phase = "sample"
    /\ \E sampled \in (IF remote = Absent THEN {Absent, ParentDenied, DirectDenied} ELSE {remote}):
          lookup' = [lookup EXCEPT !.phase = "select", !.sampled = sampled,
                      !.listingsAtCapture = cache.listings,
                      !.accessAtCapture = cache.listedAccess + cache.probedAccess]
    /\ UNCHANGED <<remote, restored, cache>>

ChangeFile ==
    /\ ~Terminal
    /\ \/ /\ remote = Old /\ remote' = New /\ UNCHANGED restored
       \/ /\ remote \in {Old, New} /\ remote' = Absent /\ UNCHANGED restored
       \/ /\ remote = Absent /\ ~restored /\ remote' = New /\ restored' = TRUE
    /\ UNCHANGED <<cache, lookup>>

PublishListing ==
    /\ ~Terminal
    /\ cache.listings < 3
    /\ cache' = [cache EXCEPT !.history = Publish(@, remote), !.lastListing = remote,
                  !.listings = @ + 1, !.listedAccess = IF remote = Absent THEN @ ELSE @ + 1]
    /\ UNCHANGED <<remote, restored, lookup>>

ConfirmListAccess ==
    /\ ~Terminal /\ remote # Absent /\ cache.probedAccess = 0
    /\ cache' = [cache EXCEPT !.probedAccess = 1]
    /\ UNCHANGED <<remote, restored, lookup>>

SelectLookup ==
    /\ lookup.phase = "select"
    /\ LET history == cache.history
           retired == Retired(history, lookup.anchor)
           access == cache.listedAccess + cache.probedAccess
           superseded == \/ lookup.anchor # Len(history)
                         \/ (DeniedDirectory /\ access > lookup.accessAtResolve)
                         \/ (lookup.sampled # ParentDenied /\ cache.listings > lookup.listingsAtResolve)
           observed == IF DeniedDirectory THEN Absent ELSE lookup.sampled
           decision == IF retired THEN "retired" ELSE IF superseded THEN "superseded" ELSE "observation"
           selected == IF retired \/ observed = Absent THEN Absent
                       ELSE IF superseded THEN Latest(history) ELSE observed
           selectedHistory == IF decision = "observation" THEN Publish(history, selected) ELSE history
       IN /\ cache' = [cache EXCEPT !.history = selectedHistory]
          /\ lookup' = [lookup EXCEPT !.phase = "callback", !.decision = decision, !.selected = selected,
                         !.listingsAtSelection = cache.listings, !.accessAtSelection = access,
                         !.priorHistory = history, !.selectedHistory = selectedHistory]
    /\ UNCHANGED <<remote, restored>>

ReturnLookup ==
    /\ lookup.phase = "callback"
    /\ lookup' = [lookup EXCEPT !.phase = "returned"]
    /\ UNCHANGED <<remote, restored, cache>>

Next == Resolve \/ CaptureObservation \/ ChangeFile \/ PublishListing \/ ConfirmListAccess \/ SelectLookup \/ ReturnLookup
        \/ (Terminal /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars

SupersededLookupKeepsCacheAndAnchor ==
    lookup.decision = "superseded" => lookup.selectedHistory = lookup.priorHistory

LateOldObservationDeliversNew ==
    /\ Terminal /\ lookup.sampled = Old /\ Latest(lookup.priorHistory) = New
    /\ ~Retired(lookup.priorHistory, lookup.anchor)
    /\ lookup.listingsAtSelection > lookup.listingsAtResolve
    => /\ lookup.selected = New /\ lookup.selectedHistory = lookup.priorHistory

RetiredLookupRejectsAndKeepsCache ==
    lookup.decision = "retired" => /\ lookup.selected = Absent
                                   /\ lookup.selectedHistory = lookup.priorHistory

UnchangedLookupKeepsAnchor ==
    lookup.decision = "observation" /\ lookup.sampled = Latest(lookup.priorHistory)
    => lookup.selectedHistory = lookup.priorHistory

SupersededDenialRejectsAndKeepsCache ==
    lookup.decision = "superseded" /\ lookup.sampled \in {Absent, ParentDenied, DirectDenied}
    => /\ lookup.selected = Absent /\ lookup.selectedHistory = lookup.priorHistory

ReconfirmedAccessRejectsDenialWithoutRetirement ==
    /\ Terminal /\ DeniedDirectory /\ lookup.accessAtSelection > lookup.accessAtResolve
    => /\ lookup.selected = Absent /\ lookup.selectedHistory = lookup.priorHistory

\* Diagnostic predicates. Their counterexamples show that each outcome is reachable.
NoCurrentSuccess == ~(Terminal /\ lookup.decision = "observation" /\ lookup.selected = Old
                      /\ lookup.priorHistory = <<Old>> /\ lookup.selectedHistory = <<Old>>)
NoRefreshedSuccess == ~(Terminal /\ lookup.decision = "superseded" /\ lookup.sampled = Old
                        /\ lookup.priorHistory = <<Old, New>> /\ lookup.selected = New
                        /\ lookup.listingsAtSelection > lookup.listingsAtCapture)
NoReconfirmedSuccess == ~(Terminal /\ lookup.sampled = Old /\ lookup.priorHistory = <<New>>
                          /\ lookup.selected = New /\ lookup.listingsAtSelection > lookup.listingsAtCapture)
NoFreshStatPublishes == ~(Terminal /\ lookup.sampled = New /\ lookup.priorHistory = <<Old>>
                          /\ lookup.selected = New /\ lookup.selectedHistory = <<Old, New>>
                          /\ lookup.listingsAtSelection = lookup.listingsAtResolve)
NoRetiredRejection == ~(Terminal /\ lookup.decision = "retired" /\ lookup.sampled = Old
                        /\ Latest(lookup.selectedHistory) = Absent /\ lookup.selected = Absent)
NoReappearedRejection == ~(Terminal /\ lookup.decision = "retired" /\ lookup.sampled = Old
                           /\ Latest(lookup.selectedHistory) = New /\ lookup.selected = Absent)
NoSupersededParentDenial == ~(Terminal /\ lookup.decision = "superseded" /\ lookup.sampled = ParentDenied
                             /\ lookup.accessAtSelection > lookup.accessAtCapture
                             /\ Latest(lookup.selectedHistory) = New /\ lookup.selected = Absent)
NoReconfirmedListingProtectsBranch == ~(Terminal /\ lookup.sampled = ParentDenied /\ lookup.priorHistory = <<New>>
                                       /\ lookup.selectedHistory = <<New>> /\ lookup.selected = Absent
                                       /\ lookup.listingsAtSelection > lookup.listingsAtCapture
                                       /\ lookup.accessAtSelection > lookup.accessAtCapture)
NoAccessProbeProtectsBranch == ~(Terminal /\ lookup.sampled = ParentDenied /\ lookup.priorHistory = <<New>>
                                /\ lookup.selectedHistory = <<New>> /\ lookup.selected = Absent
                                /\ lookup.listingsAtSelection = lookup.listingsAtResolve
                                /\ lookup.accessAtSelection > lookup.accessAtCapture)
NoUnchallengedDenialRetiresBranch == ~(Terminal /\ lookup.sampled = ParentDenied /\ lookup.priorHistory = <<Old>>
                                      /\ lookup.selectedHistory = <<Old, Absent>> /\ lookup.selected = Absent
                                      /\ lookup.accessAtSelection = lookup.accessAtResolve)

NoDirectDenialAfterFolderAccess == ~(Terminal /\ lookup.sampled = DirectDenied /\ lookup.priorHistory = <<New>>
                                    /\ lookup.selectedHistory = <<New>> /\ lookup.selected = Absent
                                    /\ lookup.listingsAtSelection = lookup.listingsAtResolve
                                    /\ lookup.accessAtSelection > lookup.accessAtCapture)
NoUnchallengedDirectDenialRetiresFolder == ~(Terminal /\ lookup.sampled = DirectDenied
                                            /\ lookup.priorHistory = <<Old>>
                                            /\ lookup.selectedHistory = <<Old, Absent>> /\ lookup.selected = Absent
                                            /\ lookup.listingsAtSelection = lookup.listingsAtResolve
                                            /\ lookup.accessAtSelection = lookup.accessAtResolve)

\* A stronger property that requires the already-selected result to stay current
\* across the executor hop to FileProviderExtension's completion handler.
CallbackUsesLatestListing == Terminal /\ cache.lastListing = New /\ cache.listings > lookup.listingsAtSelection
                             => lookup.selected # Old

=============================================================================
