----------------------------- MODULE M4Read -----------------------------
EXTENDS Integers

CONSTANTS LowBits, MaxFrame, MaxCount, OriginalSize, WorldChanges, AllowUSBSerialReuse

ASSUME /\ LowBits >= 1 /\ MaxFrame >= 1 /\ MaxCount >= 1 /\ OriginalSize >= 0 /\ WorldChanges >= 0
       /\ AllowUSBSerialReuse \in BOOLEAN

VARIABLES world, cache, read
vars == <<world, cache, read>>

Formats == {"modern", "legacy"}
Modulus == 2 ^ LowBits
NoEvidence == <<"none", 0>>
Original == 0
Changed == 1
Wrapped == 2
FileVersions == {Original, Changed, Wrapped}
ActualSize(v) == CASE v = Original -> OriginalSize
                   [] v = Changed -> OriginalSize + 1
                   [] OTHER -> OriginalSize + Modulus
LowWord(v) == ActualSize(v) % Modulus
MTime(v) == IF v = Changed THEN 1 ELSE 0

Observation(format, v) == <<format, IF format = "legacy" /\ v = Wrapped THEN Original ELSE v>>
IsFull(e) == e[1] = "modern"
ObservationsAgree(a, b) ==
    IF IsFull(a) /\ IsFull(b) THEN a = b
    ELSE /\ LowWord(a[2]) = LowWord(b[2]) /\ MTime(a[2]) = MTime(b[2])

MetadataToken(e, mixed) == IF mixed THEN <<LowWord(e[2]), MTime(e[2])>> ELSE <<e[2]>>
Version(entry, mixed) == <<MetadataToken(entry.base, mixed), IF mixed THEN entry.fingerprint ELSE NoEvidence>>
MixedFormats == read.statMode = "legacy" \/ read.listMode = "legacy"
FinderToken(entry) == Version(entry, MixedFormats)

InitialCache(format, present) ==
    LET listed == Observation(format, Original)
    IN [present |-> present, base |-> listed, best |-> listed,
        fingerprint |-> IF format = "modern" THEN listed ELSE NoEvidence]

RecordObservation(entry, observed, lookup) ==
    LET compatible == ObservationsAgree(observed, entry.base)
        base == IF observed[1] # entry.base[1] /\ compatible /\ (lookup \/ ~IsFull(observed))
                THEN entry.base ELSE observed
        full == IF IsFull(observed) THEN observed
                ELSE IF compatible /\ IsFull(entry.best) THEN entry.best ELSE NoEvidence
        provedChange == compatible /\ IsFull(entry.best) /\ entry.best # full
        fingerprint == IF IsFull(base) \/ (compatible /\ entry.fingerprint # NoEvidence) \/ provedChange
                       THEN full ELSE NoEvidence
    IN [entry EXCEPT !.base = base, !.best = IF full = NoEvidence THEN base ELSE full,
                     !.fingerprint = fingerprint]

LengthFor(initial, prior) ==
    IF IsFull(prior) /\ ObservationsAgree(initial, prior) THEN <<"exact", ActualSize(prior[2])>>
    ELSE IF IsFull(initial) THEN <<"exact", ActualSize(initial[2])>>
    ELSE <<"lowWord", LowWord(initial[2])>>

Matches(length, count) ==
    CASE length[1] = "exact"   -> count = length[2]
      [] length[1] = "lowWord" -> count % Modulus = length[2]
      [] length[1] = "unknown" -> TRUE
      [] OTHER                 -> FALSE

Terminal == read.phase \in {"handed", "error"}
Authorized == world.peer = "intended" \/ (AllowUSBSerialReuse /\ world.peer = "sameUSBSerial")
LiveVolume == world.mount = "original"
LiveParents == world.parent = "listable"
SocketAlive == world.peer = read.socket /\ Authorized
Cancelled == read.cancel # "none"
Specific == read.request = "specific"

Init ==
    /\ world = [peer |-> "intended", mount |-> "original", parent |-> "listable",
                metadata |-> Original, bytes |-> "original", remaining |-> WorldChanges]
    /\ \E statMode, listMode \in Formats, present \in BOOLEAN,
          request \in {"latest", "specific"} :
         /\ cache = InitialCache(listMode, present)
         /\ read = [phase |-> "beforeStage", owner |-> "none", cleanup |-> "unneeded",
                     reply |-> "none", error |-> "none", cancel |-> "none",
                     statMode |-> statMode, listMode |-> listMode, request |-> request,
                     requested |-> Version(cache, statMode = "legacy" \/ listMode = "legacy"), starting |-> cache,
                     socket |-> "none", initial |-> NoEvidence, final |-> NoEvidence,
                     length |-> <<"unset", 0>>, count |-> 0, pending |-> 0,
                     haveDone |-> FALSE, closed |-> FALSE, foreignBytes |-> FALSE, newMountBytes |-> FALSE,
                     rewrittenBytes |-> FALSE, returned |-> NoEvidence]

Advance(phase) == read' = [read EXCEPT !.phase = phase]

Fail(reason) == read' = [read EXCEPT !.phase = "failing", !.error = reason]

Checkpoint(phase) == IF read.cancel = "task" THEN Fail("cancelled") ELSE Advance(phase)

(* Observations and cache commits can interleave with the remote changes. *)
ChangeWorld(update) ==
    /\ ~Terminal /\ world.remaining > 0
    /\ world' = [update EXCEPT !.remaining = world.remaining - 1]
    /\ UNCHANGED <<cache, read>>

Disconnect ==
    /\ world.peer = "intended"
    /\ ChangeWorld([world EXCEPT !.peer = "disconnected"])

ReplaceDevice ==
    /\ world.peer = "intended"
    /\ ChangeWorld([world EXCEPT !.peer = "replacement"])

RevokeAuthorization ==
    /\ world.peer = "intended"
    /\ ChangeWorld([world EXCEPT !.peer = "unauthorized"])

ReuseUSBSerial ==
    /\ AllowUSBSerialReuse /\ world.peer = "intended"
    /\ ChangeWorld([world EXCEPT !.peer = "sameUSBSerial"])

ChangeMount ==
    /\ world.mount = "original"
    /\ \E mount \in {"missing", "replacement", "unlistable"} :
         ChangeWorld([world EXCEPT !.mount = mount])

ChangeParent ==
    /\ world.parent = "listable"
    /\ \E parent \in {"denied", "missing"} :
         ChangeWorld([world EXCEPT !.parent = parent])

RewriteFile ==
    /\ world.bytes = "original"
    /\ \E version \in FileVersions :
         ChangeWorld([world EXCEPT !.metadata = version, !.bytes = "rewritten"])

Cancel ==
    /\ ~Terminal /\ read.cancel = "none"
    /\ \E flag \in {"progress", "task"} : read' = [read EXCEPT !.cancel = flag]
    /\ UNCHANGED <<world, cache>>

DeliverTaskCancellation ==
    /\ ~Terminal /\ read.cancel = "progress"
    /\ read' = [read EXCEPT !.cancel = "task"]
    /\ UNCHANGED <<world, cache>>

PublishObservation(lookup) ==
    /\ ~Terminal /\ Authorized /\ LiveVolume /\ LiveParents /\ cache.present
    /\ LET updated == RecordObservation(cache, Observation(IF lookup THEN read.statMode ELSE read.listMode,
                                                          world.metadata), lookup)
       IN /\ updated # cache /\ cache' = updated
    /\ UNCHANGED <<world, read>>

ConcurrentListing == PublishObservation(FALSE)
ConcurrentLookup == PublishObservation(TRUE)

RetireScope ==
    /\ ~Terminal /\ Authorized /\ cache.present /\ (~LiveVolume \/ ~LiveParents)
    /\ cache' = [cache EXCEPT !.present = FALSE]
    /\ UNCHANGED <<world, read>>

(* Browser.stageDownload owns an exclusive URL before the browser resolves the ID. *)
StageCheck == read.phase = "beforeStage" /\ Checkpoint("create")

CreateStage ==
    /\ read.phase = "create"
    /\ read' = [read EXCEPT !.phase = "resolveBefore", !.owner = "browser"]

ResolveBefore ==
    /\ read.phase = "resolveBefore"
    /\ IF cache.present THEN Advance("volumeBefore") ELSE Fail("staleID")

VolumeBefore ==
    /\ read.phase = "volumeBefore"
    /\ CASE ~Authorized -> Fail("transport")
          [] read.cancel = "task" -> Fail("cancelled")
          [] ~LiveVolume \/ ~cache.present -> Fail("staleID")
          [] OTHER -> read' = [read EXCEPT !.phase = "parentBefore", !.starting = cache]

ParentsBefore ==
    /\ read.phase = "parentBefore"
    /\ CASE Specific /\ FinderToken(read.starting) # read.requested -> Fail("version")
          [] read.cancel = "task" -> Fail("cancelled")
          [] ~Authorized -> Fail("transport")
          [] ~LiveParents \/ ~cache.present -> Fail("staleID")
          [] OTHER -> Advance("transportCandidate")

(* A transport number can name a different peer by the time it is selected. *)
TransportCandidate ==
    /\ read.phase = "transportCandidate"
    /\ IF Authorized THEN Advance("selectSocket") ELSE Fail("transport")

SelectSocket ==
    /\ read.phase = "selectSocket"
    /\ IF read.cancel = "task" THEN Fail("cancelled")
       ELSE IF world.peer = "disconnected" THEN Fail("transport")
       ELSE read' = [read EXCEPT !.phase = "authorizeSocket", !.socket = world.peer]

AuthorizeSocket ==
    /\ read.phase = "authorizeSocket"
    /\ IF SocketAlive THEN Advance("initialStat") ELSE Fail("transport")

StatAvailable == SocketAlive /\ world.mount # "missing" /\ world.parent # "missing"

InitialStat ==
    /\ read.phase = "initialStat"
    /\ LET initial == Observation(read.statMode, world.metadata)
       IN CASE ~StatAvailable -> Fail("stat")
             [] Specific /\ (MetadataToken(initial, MixedFormats) # MetadataToken(read.starting.base, MixedFormats)
                              \/ ~ObservationsAgree(initial, read.starting.best)) -> Fail("version")
             [] OTHER -> read' = [read EXCEPT !.phase = "sendRECV", !.initial = initial,
                                              !.length = LengthFor(initial, read.starting.best)]

SendRECV ==
    /\ read.phase = "sendRECV"
    /\ IF SocketAlive THEN Checkpoint("frame") ELSE Fail("transport")

(* Only a complete payload reaches the file. Malformed reply classes enter FrameFailure. *)
ReadDataHeader ==
    /\ read.phase = "frame" /\ SocketAlive /\ read.cancel # "task"
    /\ \E size \in 1..MaxFrame :
         /\ read.count + size <= MaxCount
         /\ IF read.length[1] = "exact" /\ read.count + size > read.length[2]
            THEN Fail("length")
            ELSE read' = [read EXCEPT !.phase = "payload", !.pending = size]

WritePayload ==
    /\ read.phase = "payload" /\ SocketAlive
    /\ IF read.cancel = "task" THEN Fail("cancelled")
       ELSE read' = [read EXCEPT !.phase = "frame", !.count = @ + read.pending, !.pending = 0,
                      !.foreignBytes = @ \/ read.socket # "intended",
                      !.newMountBytes = @ \/ world.mount = "replacement",
                      !.rewrittenBytes = @ \/ world.bytes = "rewritten"]

FinishFrames ==
    /\ read.phase = "frame" /\ SocketAlive /\ read.cancel # "task"
    /\ IF Matches(read.length, read.count)
       THEN read' = [read EXCEPT !.phase = "finalStat", !.haveDone = TRUE]
       ELSE Fail("length")

FrameFailure ==
    /\ read.phase \in {"frame", "payload"}
    /\ CASE read.cancel = "task" -> Fail("cancelled")
          [] ~SocketAlive -> Fail("transport")
          [] read.phase = "payload" -> Fail("shortPayload") \/ Fail("stageWrite")
          [] OTHER -> Fail("eofBeforeDONE") \/ Fail("remoteFAIL")
                       \/ Fail("invalidDATA") \/ Fail("invalidDONE")

FinalStat ==
    /\ read.phase = "finalStat"
    /\ LET final == Observation(read.statMode, world.metadata)
       IN CASE ~StatAvailable -> Fail("stat")
             [] final # read.initial -> Fail("version")
             [] OTHER -> read' = [read EXCEPT !.phase = "checkAfterRECV", !.final = final]

AfterRECV == read.phase = "checkAfterRECV" /\ Checkpoint("resolveAfter")
ResolveAfter ==
    /\ read.phase = "resolveAfter"
    /\ IF cache.present THEN Advance("volumeAfter") ELSE Fail("staleID")

VolumeAfter ==
    /\ read.phase = "volumeAfter"
    /\ CASE ~Authorized -> Fail("transport")
          [] read.cancel = "task" -> Fail("cancelled")
          [] ~LiveVolume \/ ~cache.present -> Fail("staleID")
          [] OTHER -> Advance("parentAfter")

ParentsAfter ==
    /\ read.phase = "parentAfter"
    /\ CASE read.cancel = "task" -> Fail("cancelled")
          [] ~Authorized -> Fail("transport")
          [] ~LiveParents \/ ~cache.present -> Fail("staleID")
          [] OTHER -> Advance("reconcile")

(* These cache checks and recordLookup execute without an actor suspension. *)
Reconcile ==
    /\ read.phase = "reconcile"
    /\ UNCHANGED world
    /\ IF ~cache.present \/ cache.best \notin {read.starting.best, read.final}
          \/ (Specific /\ (FinderToken(cache) # read.requested \/ ~ObservationsAgree(read.final, cache.best)))
       THEN /\ Fail("version") /\ UNCHANGED cache
       ELSE LET next == RecordObservation(cache, read.final, TRUE)
            IN /\ cache' = next
               /\ IF Specific /\ FinderToken(next) # read.requested THEN Fail("version")
                  ELSE read' = [read EXCEPT !.phase = "close", !.returned = FinderToken(next)]

CloseStage ==
    /\ read.phase = "close"
    /\ read' = [read EXCEPT !.phase = "checkAfterClose", !.closed = TRUE]

AfterClose ==
    /\ read.phase = "checkAfterClose"
    /\ IF read.cancel = "task" THEN Fail("cancelled")
       ELSE read' = [read EXCEPT !.phase = "checkCallback", !.owner = "extension"]

CheckCallback ==
    /\ read.phase = "checkCallback"
    /\ IF Cancelled THEN Fail("cancelled") ELSE Advance("callback")

(* Updating Progress and invoking the callback are after the last cancellation check. *)
Handoff ==
    /\ read.phase = "callback"
    /\ read' = [read EXCEPT !.phase = "handed", !.owner = "provider", !.reply = "urlAndItem"]

StageFailure ==
    /\ CASE read.phase = "create" -> Fail("stageCreate")
          [] read.phase = "resolveBefore" -> Fail("stageOpen")
          [] read.phase = "close" -> Fail("stageClose")
          [] OTHER -> FALSE

Cleanup ==
    /\ read.phase = "failing"
    /\ IF read.owner \in {"browser", "extension"}
       THEN \/ read' = [read EXCEPT !.phase = "reportError", !.owner = "none", !.cleanup = "removed"]
            \/ read' = [read EXCEPT !.phase = "reportError", !.owner = "orphan", !.cleanup = "failed"]
       ELSE Advance("reportError")

ReportError ==
    /\ read.phase = "reportError"
    /\ read' = [read EXCEPT !.phase = "error", !.reply = IF Cancelled THEN "userCancelled" ELSE "errorOnly"]

FetchStep ==
    /\ UNCHANGED <<world, cache>>
    /\ \/ StageCheck \/ CreateStage \/ ResolveBefore \/ VolumeBefore \/ ParentsBefore
       \/ TransportCandidate \/ SelectSocket \/ AuthorizeSocket \/ InitialStat \/ SendRECV
       \/ ReadDataHeader \/ WritePayload \/ FinishFrames \/ FrameFailure \/ FinalStat
       \/ AfterRECV \/ ResolveAfter \/ VolumeAfter \/ ParentsAfter \/ CloseStage \/ AfterClose
       \/ CheckCallback \/ Handoff \/ StageFailure \/ Cleanup \/ ReportError

Next == \/ FetchStep \/ Reconcile \/ Cancel \/ DeliverTaskCancellation
        \/ Disconnect \/ ReplaceDevice \/ RevokeAuthorization \/ ReuseUSBSerial
        \/ ChangeMount \/ ChangeParent \/ RewriteFile
        \/ ConcurrentListing \/ ConcurrentLookup \/ RetireScope
        \/ Terminal /\ UNCHANGED vars

Spec == Init /\ [][Next]_vars

StageOwnership ==
    /\ (read.owner = "provider") = (read.reply = "urlAndItem")
    /\ read.phase = "handed" => read.closed /\ read.cleanup = "unneeded"
    /\ read.phase = "error" =>
        /\ read.reply \in {"errorOnly", "userCancelled"}
        /\ read.owner \in {"none", "orphan"}
        /\ (read.owner = "orphan") = (read.cleanup = "failed")
        /\ (read.error \notin {"stageCreate", "cancelled"} => read.cleanup # "unneeded")

ReceiveEvidence == read.phase = "handed" =>
    /\ read.haveDone /\ read.pending = 0 /\ read.count \in 0..MaxCount
    /\ read.initial # NoEvidence /\ read.initial = read.final
    /\ read.length[1] \in {"exact", "lowWord"}
    /\ (read.length[1] = "exact" => read.count = read.length[2])
    /\ (read.length[1] = "lowWord" => \E multiple \in 0..MaxCount :
                                 read.count = read.length[2] + multiple * Modulus)
    /\ (Specific => read.returned = read.requested)

NoReadForInitiallyStaleID == ~read.starting.present => read.socket = "none"

NoForeignBytes == read.phase = "handed" => read.socket = "intended" /\ ~read.foreignBytes
NoReplacementMountBytesAtHandoff == read.phase = "handed" => ~read.newMountBytes

(* These stronger claims and negated reachability goals are checked one at a time. *)
AuthorizedAtHandoff == read.phase = "handed" => Authorized
ExportedAtHandoff == read.phase = "handed" => LiveVolume
ParentListableAtHandoff == read.phase = "handed" => LiveParents
NoSuccessAfterCancel == read.phase = "handed" => ~Cancelled
BytesMatchInitialRevision == read.phase = "handed" /\ Specific /\ read.statMode = "modern"
                              /\ read.listMode = "modern" /\ world.metadata = Original => ~read.rewrittenBytes
AbsoluteLegacyLength == read.phase = "handed" /\ read.length[1] = "lowWord" /\ world.bytes = "original" =>
    read.count = ActualSize(Original)
NoSameLowBitsRewrite == ~(read.phase = "handed" /\ Specific /\ read.length[1] = "lowWord"
                          /\ world.metadata = Wrapped /\ read.rewrittenBytes /\ read.count = ActualSize(Wrapped))
NoSuccessfulRead == ~(read.phase = "handed" /\ Specific /\ read.length[1] = "exact" /\ read.count = OriginalSize)
NoInterruptedRead == ~(read.phase = "error" /\ read.count > 0 /\ world.peer = "disconnected"
                        /\ read.error = "transport" /\ read.cleanup = "removed")
NoInitialStaleRejection == ~(read.phase = "error" /\ ~read.starting.present /\ read.error = "staleID")
NoCleanupFailure == ~(read.phase = "error" /\ read.haveDone /\ read.closed /\ read.cleanup = "failed")
NoStaleVersionRejection == ~(read.phase = "error" /\ Specific /\ read.initial = NoEvidence /\ read.error = "version")
NoPostCheckRefreshRejection == ~(read.phase = "error" /\ read.final # NoEvidence /\ read.error = "version"
                                 /\ Specific /\ read.count > 0 /\ read.statMode = "modern" /\ read.listMode = "modern"
                                 /\ cache.best \notin {read.starting.best, read.final})
NoReplacementMountBytesOnDisk == ~(read.phase = "error" /\ read.newMountBytes /\ read.cleanup = "removed")
NoReplacementSocketRejection == ~(read.phase = "error" /\ read.socket = "replacement" /\ read.error = "transport")

=============================================================================
