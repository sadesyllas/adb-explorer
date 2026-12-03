---- MODULE MediaRendering ----
EXTENDS Naturals, FiniteSets, Sequences

VARIABLE s
Fixtures == {"still", "animation", "corrupt", "movie", "unfamiliarMovie", "audioCover",
             "audioBadCover", "audioRaw", "provider", "unsupported"}
Images == {"still", "animation", "corrupt"}
Movies == {"movie", "unfamiliarMovie"}
Sizes == {1, 2}
Init == \E fixture \in Fixtures, size \in Sizes :
    s = [fixture |-> fixture, size |-> size, phase |-> "inspect", decoder |-> "none",
         alias |-> FALSE, usedAlias |-> FALSE, pixels |-> 0]
Inspect ==
    /\ s.phase = "inspect"
    /\ s' = CASE s.fixture = "corrupt" -> [s EXCEPT !.phase = "fallback"]
               [] s.fixture \in Images -> [s EXCEPT !.phase = "frame", !.decoder = "image"]
               [] OTHER -> [s EXCEPT !.phase = "media", !.alias = s.fixture = "unfamiliarMovie",
                                      !.usedAlias = s.fixture = "unfamiliarMovie"]
Decode ==
    /\ s.phase = "media"
    /\ LET decoder == CASE s.fixture \in Movies -> "video"
                          [] s.fixture = "audioCover" -> "artwork"
                          [] s.fixture \in {"audioBadCover", "audioRaw"} -> "waveform"
                          [] s.fixture = "provider" -> "preview"
                          [] OTHER -> "none"
       IN s' = [s EXCEPT !.phase = IF decoder = "none" THEN "fallback" ELSE "frame",
                         !.decoder = decoder, !.alias = FALSE]
Encode(count) ==
    /\ s.phase = "frame" /\ count \in 1..s.size
    /\ s' = [s EXCEPT !.phase = "encoded", !.pixels = count]
Cancel ==
    /\ s.phase \in {"inspect", "media", "frame"}
    /\ s' = [s EXCEPT !.phase = "cancelled", !.alias = FALSE]
Next == Inspect \/ Decode \/ (\E n \in Sizes : Encode(n)) \/ Cancel
Spec == Init /\ [][Next]_s
OutputFitsAndDoesNotHoldAlias == s.phase = "encoded" => s.pixels \in 1..s.size /\ ~s.alias
RejectedMediaHasNoThumbnail == s.fixture \in {"corrupt", "unsupported"} => s.pixels = 0
PictureTrackNeverUsesAudio == s.fixture \in Movies => s.decoder \notin {"artwork", "waveform"}
NoAnimation == ~(s.fixture = "animation" /\ s.phase = "encoded")
NoContentDetectedVideo == ~(s.usedAlias /\ s.decoder = "video" /\ s.phase = "encoded")
NoAudioArtwork == ~(s.decoder = "artwork" /\ s.phase = "encoded")
NoAudioWaveform == ~(s.decoder = "waveform" /\ s.phase = "encoded")
NoProviderPreview == ~(s.decoder = "preview" /\ s.phase = "encoded")
NoCorruptFallback == ~(s.fixture = "corrupt" /\ s.phase = "fallback")
====
