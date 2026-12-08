module urt.file.embedded_compat;

version (FreeStanding):

import urt.driver.fs.embedded_storage : EmbeddedStorage;

// Backend selection is additive: each enabled backend is consulted in turn.
version (UseSpiffs)   version = HasFileBackend;
version (UseLittleFS) version = HasFileBackend;
version (UseTuyaUF)   version = HasFileBackend;

import urt.meta : AliasSeq;

version (HasFileBackend)
{
    version (UseLittleFS)
    {
        import urt.fs.littlefs;
        private alias LittleFsBackends = AliasSeq!(LittleFsBackend);
    }
    else
        private alias LittleFsBackends = AliasSeq!();

    version (UseSpiffs)
    {
        import urt.fs.spiffs;
        private alias SpiffsBackends = AliasSeq!(SpiffsBackend);
    }
    else
        private alias SpiffsBackends = AliasSeq!();

    version (UseTuyaUF)
    {
        import urt.fs.tuya_uf : TuyaUfBackend;
        private alias TuyaUfBackends = AliasSeq!(TuyaUfBackend);
    }
    else
        private alias TuyaUfBackends = AliasSeq!();

    // The first backend is the default for new files.
    private alias ConfiguredBackends = AliasSeq!(LittleFsBackends, SpiffsBackends, TuyaUfBackends);
}
else
    private alias ConfiguredBackends = AliasSeq!();

package(urt) alias EmbeddedLegacyStorage = EmbeddedStorage!ConfiguredBackends;
