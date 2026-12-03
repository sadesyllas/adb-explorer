---- MODULE TransportMarkerLifecycle ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Nonces == 1..2
Row(nonce, endpoint) ==
    [port |-> 5037, transport |-> 9, nonce |-> nonce, serial |-> "wireless", destination |-> endpoint]
Marker(nonce) == Row(nonce, "privateEndpoint")
Unrelated == Row(0, "externalEndpoint")
NoReservation == [nonce |-> 0, target |-> 0, session |-> 0]
Reserved(nonce, target, session) == [nonce |-> nonce, target |-> target, session |-> session]

Init ==
    s = [session |-> 1, folder |-> 1, nextFolder |-> 1, proof |-> 0,
         rows |-> {Unrelated}, reservations |-> {}, local |-> 0, installs |-> 0,
         captured |-> NoReservation, phase |-> "idle", acknowledged |-> FALSE,
         lost |-> FALSE, replaced |-> FALSE, retired |-> {}, published |-> <<>>,
         unusable |-> {1}, mismatchedRetained |-> FALSE, expiredCurrent |-> FALSE]

Reserve ==
    /\ s.phase = "idle" /\ Marker(s.proof) \notin s.rows /\ s.reservations = {} /\ s.installs < 2
    /\ LET nonce == s.installs + 1
       IN s' = [s EXCEPT !.local = nonce, !.installs = nonce, !.reservations = {nonce},
                         !.captured = Reserved(nonce, s.folder, s.session), !.phase = "reserved",
                         !.acknowledged = FALSE]

InstallNoRebind ==
    /\ s.phase = "reserved" /\ s.local = s.captured.nonce
    /\ ~ (\E row \in s.rows : row.nonce = s.captured.nonce)
    /\ s' = [s EXCEPT !.rows = @ \cup {Marker(s.captured.nonce)}, !.phase = "awaiting"]

InstallReply(received) ==
    /\ s.phase = "awaiting"
    /\ s' = [s EXCEPT !.phase = IF received THEN "verify" ELSE "idle",
                       !.acknowledged = received, !.local = 0, !.lost = @ \/ ~received]

Publish ==
    /\ s.phase = "verify" /\ s.acknowledged /\ s.local = 0
    /\ s.captured.target = s.folder /\ s.captured.session = s.session
    /\ s.captured.nonce \in s.reservations /\ Marker(s.captured.nonce) \in s.rows
    /\ LET fresh == s.nextFolder + 1
       IN s' = [s EXCEPT !.phase = "idle", !.proof = s.captured.nonce, !.folder = fresh,
                         !.nextFolder = fresh, !.unusable = @ \cup {s.folder},
                         !.published = Append(@, [folder |-> fresh, former |-> s.folder,
                                                  nonce |-> s.captured.nonce, proofSession |-> s.session])]

NewSession ==
    /\ s.session = 1 /\ s.phase \in {"idle", "verify"}
    /\ s' = [s EXCEPT !.session = 2, !.unusable = @ \cup {s.folder}, !.folder = s.nextFolder + 1,
                       !.nextFolder = @ + 1, !.proof = 0,
                       !.phase = IF @ = "verify" THEN "obsoleteReply" ELSE @]

RetireObsoleteReply ==
    /\ s.phase = "obsoleteReply"
    /\ s' = [s EXCEPT !.phase = "idle"]

ExpireCurrentMarker ==
    /\ s.phase = "idle" /\ s.proof # 0 /\ Marker(s.proof) \in s.rows /\ ~s.expiredCurrent
    /\ s' = [s EXCEPT !.rows = @ \ {Marker(s.proof)}, !.expiredCurrent = TRUE]

ExternalReplacement(nonce) ==
    /\ s.phase = "idle" /\ nonce \in s.reservations \ {s.proof} /\ Marker(nonce) \in s.rows /\ ~s.replaced
    /\ s' = [s EXCEPT !.rows = (@ \ {Marker(nonce)}) \cup {Row(nonce, "externalEndpoint")}, !.replaced = TRUE]

InspectAndRetire(nonce) ==
    /\ s.phase = "idle" /\ nonce \in s.reservations
    /\ nonce # s.proof \/ Marker(nonce) \notin s.rows
    /\ s' = [s EXCEPT !.reservations = @ \ {nonce}, !.rows = @ \ {Marker(nonce)},
                       !.retired = IF Marker(nonce) \in s.rows THEN @ \cup {nonce} ELSE @,
                       !.mismatchedRetained = @ \/ Row(nonce, "externalEndpoint") \in s.rows]

Next == Reserve \/ InstallNoRebind \/ (\E received \in BOOLEAN : InstallReply(received)) \/ Publish \/ NewSession \/
        RetireObsoleteReply \/ ExpireCurrentMarker \/ (\E nonce \in Nonces : ExternalReplacement(nonce) \/ InspectAndRetire(nonce))
Spec == Init /\ [][Next]_s

PublishedProofBelongsToItsFreshFolder ==
    s.proof # 0 =>
        /\ s.folder \notin s.unusable /\ Len(s.published) > 0
        /\ Marker(s.proof) \in s.rows => s.proof \in s.reservations /\ s.local = 0
        /\ LET proof == s.published[Len(s.published)]
           IN proof.proofSession = s.session /\ proof.folder = s.folder /\ proof.nonce = s.proof
EveryPublicationReplacesThePreviousFolderID ==
    \A n \in 1..Len(s.published) :
        s.published[n].former \in s.unusable /\ s.published[n].former # s.published[n].folder
RetirementLeavesUnrelatedRowsIntact ==
    Unrelated \in s.rows /\ (s.replaced => \E n \in Nonces : Row(n, "externalEndpoint") \in s.rows)

NoLostInstallRetiredBeforeReplacementProof ==
    ~(s.lost /\ 1 \in s.retired /\ s.proof = 2 /\ s.unusable # {})
NoLaterSessionProofUsesFreshID ==
    ~(s.session = 2 /\ Len(s.published) = 2 /\ s.published[1].folder \in s.unusable /\
      s.published[2].folder = s.folder /\ Unrelated \in s.rows)
NoChangedRecordSurvivesRetirement ==
    ~(s.mismatchedRetained /\ s.replaced /\ 1 \notin s.reservations /\ Row(1, "externalEndpoint") \in s.rows)
NoObsoleteReplyWithheld == ~(s.phase = "obsoleteReply" /\ s.proof = 0)
NoExpiryRotatesFolderWithinSameSession ==
    ~(s.expiredCurrent /\ s.session = 1 /\ Len(s.published) = 2 /\
      s.published[1].folder \in s.unusable /\ s.proof = 2)
====
