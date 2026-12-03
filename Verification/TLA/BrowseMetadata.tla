---- MODULE BrowseMetadata ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Kinds == {"directory", "file", "link", "special"}
Formats == {"modern", "legacy"}
Sizes == {0, 1, 5}
Init == \E format \in Formats, kind \in Kinds, size \in Sizes :
    s = [format |-> format, kind |-> kind, actualSize |-> size, phase |-> "request",
         mtime |-> "missing", observed |-> 0, exposesExactSize |-> FALSE, action |-> "none"]
Decode(hasTime) ==
    /\ s.phase = "request"
    /\ s' = [s EXCEPT !.phase = "decoded",
                      !.observed = IF s.format = "modern" THEN s.actualSize ELSE s.actualSize % 4,
                      !.exposesExactSize = s.format = "modern",
                      !.mtime = IF hasTime THEN "known" ELSE "missing"]
Fail ==
    /\ s.phase = "request" /\ s' = [s EXCEPT !.phase = "error"]
Adapt ==
    /\ s.phase = "decoded"
    /\ s' = [s EXCEPT !.phase = "published",
                       !.action = CASE s.kind = "directory" -> "enumerate"
                                      [] s.kind = "file" -> "read"
                                      [] OTHER -> "metadataOnly"]
Next == (\E t \in BOOLEAN : Decode(t)) \/ Fail \/ Adapt
Spec == Init /\ [][Next]_s
AvailableSizeMatchesWireFormat ==
    s.phase = "published" =>
        /\ s.exposesExactSize = (s.format = "modern")
        /\ s.observed = IF s.exposesExactSize THEN s.actualSize ELSE s.actualSize % 4
SpecialKindsCannotBeOpened == (s.phase = "published" /\ s.kind \in {"link", "special"}) => s.action = "metadataOnly"
NoWideModernSize == ~(s.phase = "published" /\ s.format = "modern" /\ s.observed = 5)
NoLegacyTruncation == ~(s.phase = "published" /\ s.format = "legacy" /\ s.actualSize > s.observed)
NoLinkMetadata == ~(s.kind = "link" /\ s.action = "metadataOnly")
====
