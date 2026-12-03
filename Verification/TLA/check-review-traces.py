"""Check the TLC witness ordering used by the M13 review correspondence."""

from pathlib import Path
import re
import sys


def trace_actions(report):
    pattern = r"^State \d+: <(.+?) (?:line \d|predicate>)"
    return re.findall(pattern, report.read_text(), re.MULTILINE)


def require_order(report, expected):
    actions = trace_actions(report)
    remaining = iter(actions)
    for action in expected:
        if not any(actual == action for actual in remaining):
            raise AssertionError(f"{report.name}: missing {action!r} in order {actions}")
    return actions


CHECKS = [
    ("PermanentDelete.NoModernReplacementPreservedAfterRelaunch", [
        "HideByLookup", "Relaunch", "Request", "InspectHidden", "ResolveCandidate",
    ]),
    ("PermanentDelete.NoHiddenDenialAfterRelaunch", [
        "DenyAccess", "HideByLookup", "Relaunch", "Request", "InspectHidden", "ResolveCandidate",
    ]),
    ("RenameMove.NoDirectoryReplayAfterAccessReturns", [
        "RenameExact", "LoseReply", "DenyDestination", "Retry", "CheckTarget",
        "RestoreDestination", "Retry", "CheckTarget", "PublishMove",
    ]),
    ("RenameMove.NoVisitedChildRecoveredAlongsideReplacement", [
        "LoseReply", 'ObserveSource("lookup")', "Relaunch", 'ObserveSource("refresh")',
        "ReconcileListing", "CheckTarget", "PublishMove",
    ]),
    ("TransportMarkerLifecycle.NoLostInstallRetiredBeforeReplacementProof", [
        "Reserve", "InstallNoRebind", "InstallReply(FALSE)", "InspectAndRetire(1)",
        "Reserve", "InstallNoRebind", "InstallReply(TRUE)", "Publish",
    ]),
    ("SaveConflictNotice.NoNewBaseNoticeForSameItem", ["Present(2)"]),
    ("FinderRouting.NoRetiredPublicationIgnored", [
        'Capture("A","uniqueIntended")', "Switch", 'Capture("B","uniqueIntended")',
        'AttemptCommit("B")', 'AttemptCommit("A")',
    ]),
    ("FinderRouting.control-acceptRetiredPublisher", [
        'Capture("A","uniqueIntended")', "Switch", 'AttemptCommit("B")', 'AttemptCommit("A")',
    ]),
    ("ServerDiscovery.NoRepeatedFailedProbe", [
        'Probe("origin","originTable")', "Publish", "Inventory",
        'Probe("origin","unavailableTable")', "Publish",
    ]),
    ("ServerDiscovery.control-forgetFailedProbes", [
        'Probe("origin","originTable")', "Publish", "Inventory",
        'Probe("origin","invalidVersion")', "Publish",
    ]),
    ("FinderRefresh.NoCoalescedRefresh", ["Begin", "LoadTargets(1)", "DispatchSignals(1)"]),
    ("FinderRefresh.NoRetryAfterStoreFailureBeforeDispatch", [
        "Begin", "Failure(1)", "BackoffCompletes", "Begin", "LoadTargets(2)", "DispatchSignals(2)",
    ]),
    ("FinderRefresh.control-parallelRefresh", ["Begin", "Begin"]),
    ("InterruptedWrite.control-replayOnReconnect", ["NewRequest", "StartWrite", "Disconnect", 'Reconnect("intended")']),
    ("LiveServerInventory.NoLiveAddition", ["Open", "IndependentStart", "Poll", "Begin", "Finish"]),
    ("LiveServerInventory.NoLiveRemoval", [
        "Open", "IndependentStart", "Poll", "Begin", "Finish", "IndependentExit", "Poll", "Begin", "Finish",
    ]),
    ("LiveServerInventory.NoInFlightCompletionAfterDismiss", ["Open", "Poll", "Begin", "Dismiss", "Finish"]),
    ("WriteAdmission.NoOverlappingWriteRevalidatedAfterWait", [
        'Admit("earlier")', 'Queue("overlap")', 'Finish("earlier")', 'Admit("overlap")',
    ]),
    ("InterruptedWrite.NoReplacementRefusal", [
        "NewRequest", "StartWrite", "Disconnect", 'Reconnect("otherPhone")', "NewRequest", "StartWrite",
    ]),
    ("ServerRowGlyphs.NoFocusedActionRefusedDuringPendingStop", ["Focus(16101,\"stop\")", "Activate", "Activate"]),
    ("ServerRowGlyphs.NoObsoleteRestartDelivery", ["Activate", "FinishStop(16101)", "Activate"]),
]


if __name__ == "__main__":
    log_directory = Path(sys.argv[1])
    for name, order in CHECKS:
        actions = require_order(log_directory / f"{name}.log", order)
        print(f"{name}: {' → '.join(actions)}")
