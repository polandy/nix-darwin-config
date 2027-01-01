{
  nixpkgs.overlays = [
    (_final: prev: {
      # krunkit's gfxstream fails to build on darwin; every colima here runs vmType vz.
      colima = prev.colima.override {
        krunkit = prev.krunkit.overrideAttrs (old: { meta = old.meta // { platforms = [ ]; }; });
      };
    })
  ];
}
