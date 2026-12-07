// libFuzzer harness for SolveSpace, driven the way the headless CLI
// (src/platform/entrycli.cpp, RunCommand) drives the library:
//   SS.Init(); SS.LoadFromFile(input); SS.AfterNewFile(); <export>; SK.Clear(); SS.Clear();
//
// One source, several targets, selected at compile time with -DFUZZ_MODE=<n>:
//   1 slvs_export_dxf     .slvs sketch -> load, solve, generate -> export-view (top) to DXF
//   2 slvs_export_mesh    .slvs sketch -> load, solve, generate -> export-mesh to STL
//   3 slvs_export_step    .slvs sketch -> load, solve, generate -> export-surfaces to STEP
//   4 import_dxf          .dxf file    -> File > Import (ImportDxf) into a new sketch, then generate
//   5 import_dwg          .dwg file    -> File > Import (ImportDwg) into a new sketch, then generate
//   6 slvs_thumbnail      .slvs sketch -> load, solve -> `thumbnail` (isometric 64x64 Cairo render of
//                                         the sketch, constraints and labels; the PNG is not written)
//   7 slvs_regenerate     .slvs sketch -> load, solve -> `regenerate` (SaveToFile in export mode, to a
//                                         scratch file, never over the input) + export-wireframe to STEP
//
// Every SolveSpace entry point takes a path, so the input is written to a scratch file under
// $TMPDIR (default /tmp). Per-input state: the whole sketch (SK) and UI state (SS) are reset
// with SS.Init()/SK.Clear()/SS.Clear() exactly as the CLI does between input files; nothing
// carries over between inputs except the scratch file names, which are overwritten each time.
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <memory>
#include <unistd.h>

#include "solvespace.h"

using namespace SolveSpace;

#ifndef FUZZ_MODE
#error "define FUZZ_MODE"
#endif

static std::string g_in, g_out, g_out2;

#if FUZZ_MODE == 4 || FUZZ_MODE == 5
// File > Import calls SS.UndoRemember(), which updates the Undo/Redo menu items. The headless
// platform (guinone.cpp) has no menus, so those pointers are null there; give the import a
// do-nothing menu item, the same way the GUI platform would give it a real one. This mocks the
// GUI environment only; no SolveSpace code is replaced.
class NullMenuItem : public Platform::MenuItem {
public:
    void SetAccelerator(Platform::KeyboardEvent) override {}
    void SetIndicator(Indicator) override {}
    void SetEnabled(bool) override {}
    void SetActive(bool) override {}
};
#endif

static std::string ScratchDir() {
    const char *t = getenv("TMPDIR");
    return (t && *t) ? std::string(t) : std::string("/tmp");
}

extern "C" int LLVMFuzzerInitialize(int *argc, char ***argv) {
    Platform::InitCli(*argc, *argv);
    std::string base = ScratchDir() + "/solvespace-fuzz-" + std::to_string(getpid());
#if FUZZ_MODE == 4
    g_in = base + "-in.dxf";
#elif FUZZ_MODE == 5
    g_in = base + "-in.dwg";
#else
    g_in = base + "-in.slvs";
#endif
#if FUZZ_MODE == 1 || FUZZ_MODE == 4 || FUZZ_MODE == 5
    g_out = base + "-out.dxf";
#elif FUZZ_MODE == 2
    g_out = base + "-out.stl";
#elif FUZZ_MODE == 7
    g_out  = base + "-out.slvs";
    g_out2 = base + "-wire.step";
#else
    g_out = base + "-out.step";
#endif
    return 0;
}

static bool WriteInput(const uint8_t *data, size_t size) {
    FILE *f = fopen(g_in.c_str(), "wb");
    if(!f) return false;
    bool ok = fwrite(data, 1, size, f) == size;
    ok = (fclose(f) == 0) && ok;
    return ok;
}

extern "C" int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size) {
    if(!WriteInput(data, size)) return 0;
    Platform::Path in  = Platform::Path::From(g_in);
    Platform::Path out = Platform::Path::From(g_out);

    SS.Init();
#if FUZZ_MODE <= 3 || FUZZ_MODE >= 6
    if(SS.LoadFromFile(in)) {
        SS.AfterNewFile();
#  if FUZZ_MODE == 1
        // `solvespace-cli export-view --view top --chord-tol 1.0 -o out.dxf`
        SS.GW.projRight          = Vector::From(1, 0, 0);
        SS.GW.projUp             = Vector::From(0, 0, -1);
        SS.exportChordTol        = 1.0;
        SS.exportBackgroundColor = false;
        SS.ExportViewOrWireframeTo(out, /*exportWireframe=*/false);
#  elif FUZZ_MODE == 2
        // `solvespace-cli export-mesh --chord-tol 1.0 -o out.stl`
        SS.exportChordTol = 1.0;
        SS.ExportMeshTo(out);
#  elif FUZZ_MODE == 3
        // `solvespace-cli export-surfaces -o out.step`
        StepFileWriter sfw = {};
        sfw.ExportSurfacesTo(out);
#  elif FUZZ_MODE == 6
        // `solvespace-cli thumbnail --size 64x64 --view isometric --chord-tol 1.0 -o out.png`,
        // minus writing the PNG.
        Camera camera = {};
        camera.pixelRatio = 1;
        camera.gridFit    = true;
        camera.width      = 64;
        camera.height     = 64;
        camera.projUp     = Vector::From(-0.408, 0.816, -0.408);
        camera.projRight  = Vector::From(0.707, 0.000, -0.707);
        SS.GW.projUp      = camera.projUp;
        SS.GW.projRight   = camera.projRight;
        SS.GW.scale       = SS.GW.ZoomToFit(camera);
        camera.scale      = SS.GW.scale;
        camera.offset     = SS.GW.offset;
        SS.GenerateAll();

        CairoPixmapRenderer pixmapCanvas;
        pixmapCanvas.antialias = true;
        pixmapCanvas.SetLighting(SS.GW.GetLighting());
        pixmapCanvas.SetCamera(camera);
        pixmapCanvas.Init();
        pixmapCanvas.StartFrame();
        SS.GW.Draw(&pixmapCanvas);
        pixmapCanvas.FlushFrame();
        pixmapCanvas.FinishFrame();
        pixmapCanvas.ReadFrame();
        pixmapCanvas.Clear();
#  elif FUZZ_MODE == 7
        // `solvespace-cli regenerate --chord-tol 1.0` (to a scratch file), then
        // `solvespace-cli export-wireframe --chord-tol 1.0 -o out.step`.
        SS.exportChordTol = 1.0;
        SS.exportMode = true;
        SS.SaveToFile(out);
        SS.ExportViewOrWireframeTo(Platform::Path::From(g_out2), /*exportWireframe=*/true);
#  endif
    }
#endif
#if FUZZ_MODE == 4 || FUZZ_MODE == 5
    // GUI File > Import on a fresh sketch (solvespace.cpp, Command::IMPORT).
    SS.GW.undoMenuItem = std::make_shared<NullMenuItem>();
    SS.GW.redoMenuItem = std::make_shared<NullMenuItem>();
    SS.AfterNewFile();
#  if FUZZ_MODE == 4
    ImportDxf(in);
#  else
    ImportDwg(in);
#  endif
    SS.GenerateAll(SolveSpaceUI::Generate::UNTIL_ACTIVE);
#endif
    SK.Clear();
    SS.Clear();
    return 0;
}
