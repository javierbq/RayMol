// PyMOLBridge.mm — C bridge implementation connecting Swift to PyMOL's embedding API
// Compiled as Objective-C++ to access both the C++ PyMOL internals and ObjC Metal APIs.
//
// NOTE: PyMOL include paths come from OTHER_CPLUSPLUSFLAGS in
// PyMOLBridge.xcconfig (not HEADER_SEARCH_PATHS, which would break
// Clang module builds due to layer0/Block.h shadowing system Block.h).

#include "PyMOL.h"
#include "PyMOLOptions.h"
#include "P.h"
#include "Setting.h"        // SettingGet/SetGlobal_b, cSetting_metal_raytrace
#include "Scene.h"
#include "SceneLights.h"  // the light rig (#611): no Python
#include "MyPNG.h"        // MyPNGSetFastWrite (#601)
#include "SurfacePick.h"  // ScenePickSurface / Prepare / Release (#614)
#include "Color.h"        // ColorGet (#628)

#include "PyMOLBridgeLights.h"  // PyMOLLightRigEye, PyMOLLightEye, PYMOL_LIGHT_SET_*

#include <algorithm>
#include <cstring>

#import <Foundation/Foundation.h>
#import <Python.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>

#include "RendererMetal.h"

// The bridging header uses PyMOLHandle (void*) to avoid CPyMOL typedef
// conflicts between the bridging header and PyMOL.h. We include PyMOL.h
// directly here (not the bridging header) and cast at function boundaries.
typedef void* PyMOLHandle;
#define INST(h) static_cast<CPyMOL*>(h)

// Forward declarations from PyMOL internals
extern "C" {
  PyObject *PyInit__cmd(void);
  void init_cmd(void);
  PyObject *PyInit__champ(void);  // chempy.champ._champ (statically linked)
}

// C++-linkage forward decl (defined in layer1/SceneRender.cpp). Declared
// OUTSIDE the extern "C" block below so the call resolves to the core's
// C++ (mangled) symbol, not a C one.
void SceneRenderMetal(PyMOLGlobals *G);
void SceneUpdate(PyMOLGlobals *G, int force);   // layer1/Scene.cpp
extern void ImmBatch_SetActiveRenderer(pymol::Renderer *r);

// All PyMOLBridge_* entry points MUST have C linkage to match the Swift
// bridging header (PyMOLBridge.h declares them inside extern "C"); otherwise
// the Swift side references _PyMOLBridge_* while the .mm emits mangled C++
// names and the link fails.
extern "C" {

static int bridgeRenderHiResPNG(CPyMOL *I, const char *path, int width, int height, int rayTraced);

// --- Lifecycle ---

PyMOLHandle PyMOLBridge_New(void)
{
    CPyMOLOptions *options = PyMOLOptions_New();
    if (!options) return nullptr;

    options->show_splash = 1;
    options->internal_gui = 0;
    options->internal_feedback = 1;
    options->external_gui = 0;

    CPyMOL *instance = PyMOL_NewWithOptions(options);
    PyMOLOptions_Free(options);
    if (instance)
        PyMOL_SetHiResPNGRenderer(instance, bridgeRenderHiResPNG);
    return static_cast<PyMOLHandle>(instance);
}

void PyMOLBridge_Free(PyMOLHandle h)
{
    if (h) {
        PyMOL_Stop(INST(h));
        PyMOL_Free(INST(h));
    }
}

void PyMOLBridge_InitPython(PyMOLHandle h, const char *resourcePath)
{
    if (!h || !resourcePath) return;

    // Register the statically-linked _cmd builtin BEFORE init (top-level name only).
    PyImport_AppendInittab("_cmd", PyInit__cmd);
    // Same for _champ (chemistry/charge assignment for vacuum electrostatics
    // etc.). inittab only takes top-level names; chempy imports it as the
    // submodule chempy.champ._champ, so we pre-seed sys.modules after init.
    PyImport_AppendInittab("_champ", PyInit__champ);

    NSString *resPath     = [NSString stringWithUTF8String:resourcePath];
    NSString *pythonHome  = [resPath stringByAppendingPathComponent:@"python"];   // contains lib/python3.13
    NSString *modulesPath = [resPath stringByAppendingPathComponent:@"modules"];
    NSString *dataPath    = [resPath stringByAppendingPathComponent:@"data"];

    // Modern PyConfig boot (mirrors layer5/main_appkit.mm). NOT isolated: PyMOL
    // relies on a normally-populated sys.path + site.py. config.home must be the
    // directory CONTAINING lib/python3.13 (BeeWare layout), i.e. <res>/python.
    PyConfig config;
    PyConfig_InitPythonConfig(&config);
    config.isolated = 0;
    config.site_import = 1;
    config.write_bytecode = 0;   // signed/read-only bundle: cannot write .pyc
    config.buffered_stdio = 0;
    PyConfig_SetBytesString(&config, &config.program_name, "PyMOL");
    PyConfig_SetBytesString(&config, &config.home, [pythonHome UTF8String]);

// macOS, and iOS on real hardware. The iOS SIMULATOR is deliberately excluded: MLX
// cannot run there at all (MTLSimDevice forbids the private-storage heaps MLX's
// allocator builds — see MLXRuntime.deviceConfigured), so a simulator that claimed a
// host would let cmd.predict submit a job whose only possible outcome is an abort.
// Leaving the variable unset makes host.available() False, and the predictor refuses
// with the accurate "needs the RayMol application host" message instead. This mirrors
// PredictAvailability on the Swift side; the two must agree.
#if TARGET_OS_OSX || (TARGET_OS_IOS && !TARGET_OS_SIMULATOR)
    // Tells modules/pymol/predictors/host.py that a host is listening for PREDICT:
    // markers on the feedback line. There is no Python->Swift call path, so this
    // variable IS how Python knows inference is reachable; absent under headless
    // `pymol -c`, the predictor correctly reports itself unavailable instead of
    // submitting a job nothing would pick up.
    //
    // MUST be set BEFORE Py_InitializeFromConfig. Python builds os.environ once, at
    // interpreter startup, so a later C setenv is invisible to os.environ even
    // though C getenv still sees it. (The PYMOL_PATH/PYMOL_DATA setenv calls below
    // are after init and get away with it only because PyMOL's own Python layer
    // assigns those into os.environ itself.)
    setenv("RAYMOL_PREDICT_HOST", "1", 1);
    // Which inference runtimes are actually LINKED into this build. A host is not one
    // capability but several: BoltzJobManager implements "boltz" and nothing else, so a
    // predictor whose backend is missing refuses in check_available rather than
    // submitting a job that BoltzJobManager.preflight would refuse -- after the user had
    // waited out a weight download. Keep in step with BoltzJobManager.boltzRuntime and
    // ProtenixJobManager.runtimeName; add a name here only when its runtime actually
    // ships, because check_available trusts this list to decide what can run.
    // iOS carries the Boltz runtime ONLY. Protenix is deliberately not ported: it
    // peaks near 3.9 GB at 400 residues (modules/pymol/predictors/protenix.py), which
    // is past an iPhone's jetsam ceiling, and ProtenixJobManager/ProtenixSizeGuard stay
    // behind `#if os(macOS)`. Advertising "protenix" here would let check_available
    // green-light a predictor whose Swift half does not exist in this binary, and the
    // user would only find out after waiting out a weight download.
    // "rfd3" is a backbone GENERATOR rather than a predictor, and it is in this same
    // list on purpose: the list advertises which Swift inference runtimes are LINKED,
    // and both surfaces ask the same question through host.supported_runtimes(). A
    // second variable would be a second thing to forget. macOS only, like protenix:
    // RFD3JobManager, RFD3Runtime and RFD3SizeGuard are all behind `#if os(macOS)`, and
    // one design against a full-length target peaks near half a 36 GiB Mac.
#if TARGET_OS_OSX
    // "rfd4" joins it on the same terms: a second backbone GENERATOR, macOS only, with
    // RFD4JobManager, RFD4Runtime and RFD4SizeGuard all behind `#if os(macOS)`. Its
    // memory profile is the reason it stays off iOS rather than merely following rfd3 —
    // peak is quadratic in token count and reaches 6.62 GB at 638 tokens even at fp16,
    // which is past an iPhone's jetsam ceiling by a wide margin.
    // Not released yet (#932): advertised only with RAYMOL_EXPERIMENTAL_RFD4 set, the
    // same flag that makes pymol.generators register it.
    if (getenv("RAYMOL_EXPERIMENTAL_RFD4")) {
        setenv("RAYMOL_PREDICT_RUNTIMES", "boltz,protenix,rfd3,rfd4", 1);
    } else {
        setenv("RAYMOL_PREDICT_RUNTIMES", "boltz,protenix,rfd3", 1);
    }
#else
    setenv("RAYMOL_PREDICT_RUNTIMES", "boltz", 1);
#endif
#endif

    PyStatus status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        NSLog(@"[PyMOL] Python init failed: %s", status.err_msg ? status.err_msg : "(unknown)");
        return;
    }

    init_cmd();   // register pymol._cmd in sys.modules

    PyObject *sysPath = PySys_GetObject("path");
    if (sysPath) {
        PyObject *p = PyUnicode_FromString([modulesPath UTF8String]);
        PyList_Insert(sysPath, 0, p);
        Py_DECREF(p);
    }

    setenv("PYMOL_PATH", [resPath UTF8String], 1);
    setenv("PYMOL_DATA", [dataPath UTF8String], 1);

    // _champ is a TOP-LEVEL builtin (inittab), but chempy/champ/__init__.py does
    // `from . import _champ` (i.e. imports chempy.champ._champ). Pre-seed
    // sys.modules so that submodule import resolves to the builtin — otherwise
    // charge assignment (util.protein_vacuum_esp etc.) raises ImportError.
    PyRun_SimpleString(
        "import sys, importlib\n"
        "try:\n"
        "    sys.modules.setdefault('chempy.champ._champ', importlib.import_module('_champ'))\n"
        "except Exception as _e:\n"
        "    import os; os.write(2, ('[PyMOL] _champ seed failed: %r\\n' % (_e,)).encode())\n");

    // NOTE: PInit / PyMOL_Start / stage-1 happen in PyMOLBridge_Start, AFTER the
    // C subsystems exist. Calling them here (before PyMOL_Start) dereferences
    // uninitialized button-mode/Setting state and crashes.
}

void PyMOLBridge_Start(PyMOLHandle h)
{
    if (!h) return;
    // Mirror the macOS embedding sequence (layer5/main_appkit.mm): PyMOL_Start
    // brings up all C subsystems (Setting/ButMode/Scene/...), THEN PInit wires
    // the Python layer as the global instance, THEN stage 1 enables deferred
    // command processing in PyMOL_Idle. (PyMOL_StartWithPython would PInit with
    // global_instance=false; macOS uses true, so we do the steps explicitly.)
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    // Bind the high-level pymol.cmd singleton to THIS instance's globals BEFORE
    // PInit (mirrors main_appkit.mm:353). PInit wraps &SingletonPyMOLGlobals in a
    // capsule for the Python cmd singleton; without this it has no G and every
    // cmd.* call raises CmdException('G'). Also gates Python stdout->feedback.
    SingletonPyMOLGlobals = G;
    G->HaveGUI = true;
    PyMOL_Start(INST(h));
    PInit(G, true);
    PyMOL_SetPythonInitStage(INST(h), 1);

    // NOTE: ~/.raymolrc(.py) is intentionally NOT loaded here. PyMOLEngine
    // applies the RayMol theme defaults (bg color etc.) asynchronously right
    // after isReady flips true (ContentView's `applyPersistedTheme`), which
    // runs AFTER this function returns — loading raymolrc here would have it
    // clobbered by that theme re-assertion moments later. Swift instead calls
    // PyMOLBridge_RunPython("from pymol import raymolrc; raymolrc.load()")
    // at the END of applyPersistedTheme, so a user's startup script always
    // wins over the app's defaults (RayMol#225).
}

void PyMOLBridge_Stop(PyMOLHandle h)
{
    if (h) PyMOL_Stop(INST(h));
}

// --- Render loop ---

int PyMOLBridge_Idle(PyMOLHandle h)
{
    return h ? PyMOL_Idle(INST(h)) : 0;
}

void PyMOLBridge_Draw(PyMOLHandle h)
{
    if (h) PyMOL_Draw(INST(h));
}

void PyMOLBridge_Reshape(PyMOLHandle h, int width, int height)
{
    if (h) PyMOL_Reshape(INST(h), width, height, 0);
}

void PyMOLBridge_SetDisplayScale(PyMOLHandle h, int scale)
{
    if (!h || scale < 1) return;
    PyMOLGlobals* G = PyMOL_GetGlobals(INST(h));
    if (!G || SettingGetGlobal_i(G, cSetting_display_scale_factor) == scale)
        return;
    // Through the cmd path so the setting's side effects run: they update
    // _gScaleFactor and rebuild label textures at the new size.
    char val[8];
    snprintf(val, sizeof(val), "%d", scale);
    PyMOL_CmdSet(INST(h), "display_scale_factor", val, "", -1, 1, 1);
}

int PyMOLBridge_GetRedisplay(PyMOLHandle h, int reset)
{
    return h ? PyMOL_GetRedisplay(INST(h), reset) : 0;
}

// --- Input ---

// Shift incoming mouse coords (full-drawable backing px) into the letterboxed
// scene sub-rect's coordinate frame, so picking/drag line up with the render.
static void lbOffset(PyMOLHandle h, int& x, int& y)
{
    PyMOLGlobals* G = PyMOL_GetGlobals(INST(h));
    if (!G) return;
    auto* r = static_cast<pymol::RendererMetal*>(G->Renderer);
    if (!r) return;
    x -= r->letterboxOriginX();
    y -= r->letterboxOriginY();
}

void PyMOLBridge_Button(PyMOLHandle h, int button, int state,
                        int x, int y, int modifiers)
{
    if (!h) return;
    lbOffset(h, x, y);
    PyMOL_Button(INST(h), button, state, x, y, modifiers);
}

void PyMOLBridge_Drag(PyMOLHandle h, int x, int y, int modifiers)
{
    if (!h) return;
    lbOffset(h, x, y);
    PyMOL_Drag(INST(h), x, y, modifiers);
}

void PyMOLBridge_SetLetterboxAspect(PyMOLHandle h, float aspect)
{
    if (!h) return;
    PyMOLGlobals* G = PyMOL_GetGlobals(INST(h));
    if (!G) return;
    auto* r = static_cast<pymol::RendererMetal*>(G->Renderer);
    if (r) r->setLetterboxAspect(aspect);
}

void PyMOLBridge_SetSelectionColor(PyMOLHandle h, float r, float g, float b)
{
    if (!h) return;
    PyMOLGlobals* G = PyMOL_GetGlobals(INST(h));
    if (!G || !G->Renderer) return;
    G->Renderer->setSelectionColor(r, g, b);
}

void PyMOLBridge_SetPreselectionColor(PyMOLHandle h, float r, float g, float b)
{
    if (!h) return;
    PyMOLGlobals* G = PyMOL_GetGlobals(INST(h));
    if (!G || !G->Renderer) return;
    G->Renderer->setPreselectionColor(r, g, b);
}

void PyMOLBridge_CapturePNG(PyMOLHandle h, const char* path)
{
    if (!h || !path) return;
    PyMOLGlobals* G = PyMOL_GetGlobals(INST(h));
    if (!G) return;
    auto* r = static_cast<pymol::RendererMetal*>(G->Renderer);
    if (r) r->requestPNGCapture(std::string(path));
}

int PyMOLBridge_SupportsRayTracing(PyMOLHandle h)
{
    if (!h) return -1;
    PyMOLGlobals* G = PyMOL_GetGlobals(INST(h));
    if (!G) return -1;
    auto* r = static_cast<pymol::RendererMetal*>(G->Renderer);
    if (!r) return -1;
    return r->rtSupported() ? 1 : 0;
}

int PyMOLBridge_InvokeKey(const char *key)
{
    if (!key || !key[0]) return 0;
    PyMOLGlobals *G = SingletonPyMOLGlobals;
    if (!G) return 0;
    int blk = PAutoBlock(G);
    int fired = 0;
    // pymol.raymol_keys.invoke(key) — fires the cmd.set_key binding via
    // pymol.internal._invoke_key(key, quiet=1) (the routine cmd._special and
    // cmd._ctrl funnel through), then for a bare F-key / special-key name with
    // no binding recalls the scene or view of that name, as desktop PyMOL's
    // _special does (#260). _special itself is not called: it also grabs the
    // arrow keys for the core's hidden Ortho prompt, which RayMol doesn't use.
    // quiet=1 suppresses the "No key mapping" print for the (very common)
    // unbound case.
    PyObject *mod = PyImport_ImportModule("pymol.raymol_keys");
    if (mod) {
        PyObject *res = PyObject_CallMethod(mod, "invoke", "s", key);
        if (res) {
            fired = PyObject_IsTrue(res) == 1 ? 1 : 0;
            Py_DECREF(res);
        }
        if (PyErr_Occurred()) {
            // The user's bound callable raised. A binding DID exist, so
            // consume the key (fired = 1) — same policy as any other PyMOL
            // script error. Print so the user sees the traceback.
            PyErr_Print();
            fired = 1;
        }
        Py_DECREF(mod);
    } else {
        // pymol.raymol_keys could not be imported (shutdown, corrupted state).
        // No binding could have fired, so leave fired = 0 so the key falls
        // through to the macOS menus. Print the error and clear it.
        PyErr_Print();
    }
    PAutoUnblock(G, blk);
    return fired;
}

int PyMOLBridge_IsUserBoundKey(const char *key)
{
    if (!key || !key[0]) return 0;
    PyMOLGlobals *G = SingletonPyMOLGlobals;
    if (!G) return 0;
    int blk = PAutoBlock(G);
    int bound = 0;
    // pymol.raymol_keys.is_user_bound(key): true for an ALT-/CTSH- key whose
    // cmd.key_mappings entry differs from the stock table (#261). It never
    // raises; a failed import leaves bound = 0 so the text field keeps the key.
    PyObject *mod = PyImport_ImportModule("pymol.raymol_keys");
    if (mod) {
        PyObject *res = PyObject_CallMethod(mod, "is_user_bound", "s", key);
        if (res) {
            bound = PyObject_IsTrue(res) == 1 ? 1 : 0;
            Py_DECREF(res);
        }
        if (PyErr_Occurred()) PyErr_Clear();
        Py_DECREF(mod);
    } else {
        PyErr_Clear();
    }
    PAutoUnblock(G, blk);
    return bound;
}

// --- Context management ---

void PyMOLBridge_PushValidContext(PyMOLHandle h)
{
    if (h) PyMOL_PushValidContext(INST(h));
}

void PyMOLBridge_PopValidContext(PyMOLHandle h)
{
    if (h) PyMOL_PopValidContext(INST(h));
}

// --- Python execution ---

void PyMOLBridge_RunCommand(const char *command)
{
    if (!command) return;
    // Route through PyMOL's command interpreter (cmd.do) so input is parsed as
    // PyMOL command language ("load ...", "show cartoon", "python ... python
    // end"), NOT raw Python. Use PyMOL's GIL model (PAutoBlock), NOT
    // PyGILState_Ensure — mixing the two with PyMOL_Idle's manual GIL corrupts
    // the interpreter thread state.
    PyMOLGlobals *G = SingletonPyMOLGlobals;
    if (!G) return;
    int blk = PAutoBlock(G);
    PyObject *pymol = PyImport_ImportModule("pymol");
    if (pymol) {
        PyObject *cmd = PyObject_GetAttrString(pymol, "cmd");
        if (cmd) {
            PyObject *res = PyObject_CallMethod(cmd, "do", "s", command);
            Py_XDECREF(res);
            Py_DECREF(cmd);
        }
        Py_DECREF(pymol);
    }
    if (PyErr_Occurred()) PyErr_Print();
    PAutoUnblock(G, blk);
}

int PyMOLBridge_GetView(PyMOLHandle h, float *view, int count)
{
    if (!h || !view || count != static_cast<int>(cSceneViewSize)) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    SceneGetView(G, view);
    return 1;
}

int PyMOLBridge_SetView(PyMOLHandle h, const float *view, int count, float animate)
{
    if (!h || !view || count != static_cast<int>(cSceneViewSize)) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    SceneViewType captured;
    for (std::size_t i = 0; i < cSceneViewSize; ++i) captured[i] = view[i];
    SceneSetView(G, captured, 1, animate, 1);
    return 1;
}

int PyMOLBridge_TurnZ(PyMOLHandle h, float degrees)
{
    // PyMOL's C API turn (layer5/PyMOL.cpp): SceneRotate about z under
    // PYMOL_API_LOCK, the API lock cmd.turn's `with lockcm` holds and the
    // one-finger rotate (PyMOL_Drag) takes, the same rotation CmdTurn's
    // SceneRotateAxis does. PYMOL_API_LOCK skips the body during a modal
    // draw, where cmd.turn refuses (APIEnterNotModal); that is reported as 0
    // here. SceneRotate invalidates the scene, so the display link redraws.
    if (!h || PyMOL_GetModalDraw(INST(h))) return 0;
    return PyMOL_CmdTurn(INST(h), 'z', degrees).status == PyMOLstatus_SUCCESS ? 1 : 0;
}

// --- Light rig (#611, spec §4.4) ---
// Main thread only. These call only the scene's light-rig functions
// (SceneLightsJSON / SceneLightSet / SceneLightsResolve, layer1/SceneLights.h),
// which are plain C++: no Python, no GIL, so a drag can call LightSet once per
// tick. testing/tests/raymol/lighting_bridge.py checks these bodies in CI.

char *PyMOLBridge_LightsJSON(PyMOLHandle h)
{
    if (!h) return nullptr;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return nullptr;
    const auto json = SceneLightsJSON(G);
    return json ? strdup(json->c_str()) : nullptr;
}

int PyMOLBridge_LightSet(PyMOLHandle h, int index, const char *field, double value)
{
    if (!h) return PYMOL_LIGHT_SET_NO_RIG;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return PYMOL_LIGHT_SET_NO_RIG;
    if (!field) return PYMOL_LIGHT_SET_UNKNOWN_FIELD;
    return static_cast<int>(SceneLightSet(G, index, field, &value, 1));
}

int PyMOLBridge_LightSetVector(PyMOLHandle h, int index, const char *field, double x, double y, double z)
{
    if (!h) return PYMOL_LIGHT_SET_NO_RIG;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return PYMOL_LIGHT_SET_NO_RIG;
    if (!field) return PYMOL_LIGHT_SET_UNKNOWN_FIELD;
    const double v[3] = {x, y, z};
    return static_cast<int>(SceneLightSet(G, index, field, v, 3));
}

int PyMOLBridge_LightsEyeSpace(PyMOLHandle h, PyMOLLightRigEye *rig, PyMOLLightEye *lights, int capacity)
{
    if (!h) return -1;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return -1;
    const auto eye = SceneLightsResolve(G);
    if (!eye) return -1;
    const int count = static_cast<int>(eye->lights.size());
    if (rig) {
        for (int k = 0; k < 3; ++k) rig->centre[k] = eye->centre[k];
        rig->size = eye->size;
        rig->enabled = eye->enabled ? 1 : 0;
        rig->hasFrame = eye->hasFrame ? 1 : 0;
        rig->count = count;
    }
    const int filled = lights ? std::min(count, std::max(capacity, 0)) : 0;
    for (int i = 0; i < filled; ++i) {
        const pymol::LightEye &src = eye->lights[i];
        PyMOLLightEye &dst = lights[i];
        for (int k = 0; k < 3; ++k) {
            dst.position[k] = src.position[k];
            dst.target[k] = src.target[k];
            dst.direction[k] = src.direction[k];
        }
        dst.aimDistance = src.aimDistance;
        dst.cosOuter = src.cosOuter;
        dst.cosInner = src.cosInner;
        dst.orbit = src.orbit;
        dst.pitch = src.pitch;
        dst.radius = src.radius;
        dst.anchor = src.anchor == pymol::LightAnchor::Pinned ? 1 : 0;
        dst.aim = src.aim == pymol::LightAim::Point ? 1 : 0;
        dst.shadow = src.shadow ? 1 : 0;
        dst.outline = src.outline ? 1 : 0;
        dst.shadowSlot = -1;
    }
    // #673: each light's shadow-map slot, from the same plan the renderer and
    // _light_frame make (SceneLightsFrame). Planned only when a shadow could
    // exist (the rig on and some light shadowed), so the per-frame read stays
    // cheap otherwise; SceneLightsFrame writes nothing.
    bool hasShadow = false;
    for (int i = 0; i < count && !hasShadow; ++i) hasShadow = eye->lights[i].shadow;
    if (filled > 0 && eye->enabled && hasShadow) {
        const SceneLightFrame frame = SceneLightsFrame(G, SceneGetWorldToEye(G));
        if (frame.shadows) {
            for (int s = 0; s < frame.shadows->count; ++s) {
                const int l = frame.shadows->light[s];
                if (l >= 0 && l < filled) {
                    lights[l].shadowSlot = s;
                }
            }
        }
    }
    return count;
}

// --- The rig's air (#618) ---
// Main thread only. Calls only SceneLightsAirAnimating (layer1/SceneLights.h),
// plain C++ that writes nothing and requests no redisplay: the render loop's
// air tick asks it, so it must stay as cheap as the light functions above.
// lighting_air_msl.py (TestBridgeAndApp) checks this body in CI.
int PyMOLBridge_AirAnimating(PyMOLHandle h)
{
    if (!h) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    return SceneLightsAirAnimating(G) ? 1 : 0;
}

unsigned PyMOLBridge_DocumentGeneration(PyMOLHandle h)
{
    if (!h) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    return SceneGetDocumentGeneration(G);
}

char *PyMOLBridge_Complete(const char *text)
{
    if (!text) return nullptr;
    PyMOLGlobals *G = SingletonPyMOLGlobals;
    if (!G) return nullptr;
    int blk = PAutoBlock(G);
    char *result = nullptr;
    // cmd._parser.complete(text) — PyMOL's full CLI completion (commands, args,
    // selections, settings, file paths). Same entry point the Qt GUI uses; the
    // ambiguous-match candidate list is print()ed and reaches _get_feedback().
    PyObject *pymol = PyImport_ImportModule("pymol");
    if (pymol) {
        PyObject *cmd = PyObject_GetAttrString(pymol, "cmd");
        if (cmd) {
            PyObject *parser = PyObject_GetAttrString(cmd, "_parser");
            if (parser) {
                PyObject *res = PyObject_CallMethod(parser, "complete", "s", text);
                if (res && res != Py_None) {
                    const char *s = PyUnicode_AsUTF8(res);
                    if (s && s[0]) result = strdup(s);
                }
                Py_XDECREF(res);
                Py_DECREF(parser);
            }
            Py_DECREF(cmd);
        }
        Py_DECREF(pymol);
    }
    if (PyErr_Occurred()) PyErr_Clear();
    PAutoUnblock(G, blk);
    return result;
}

void PyMOLBridge_RunPython(const char *code)
{
    if (!code) return;
    PyMOLGlobals *G = SingletonPyMOLGlobals;
    if (!G) return;
    int blk = PAutoBlock(G);
    PyRun_SimpleString(code);
    if (PyErr_Occurred()) PyErr_Print();
    PAutoUnblock(G, blk);
}

void PyMOLBridge_RunPythonQuiet(PyMOLHandle h, const char *code)
{
    if (!code) return;
    if (!h) { PyMOLBridge_RunPython(code); return; }
    // Peek (reset=0) so a redisplay that was already pending stays pending.
    int const pendingBefore = PyMOL_GetRedisplay(INST(h), 0);
    PyMOLBridge_RunPython(code);
    // Only what the poll itself raised is dropped. The polls are read-only by
    // contract (appkit_inspector.poll_panel / poll, appkit_movie.poll): their
    // temp-selection churn changes nothing visible, so the frame it would
    // trigger is pure waste. Anything a real command changes before or after
    // this call sets the flag on its own and is untouched here.
    if (!pendingBefore)
        (void) PyMOL_GetRedisplay(INST(h), 1);
}

void PyMOLBridge_Pick(PyMOLHandle h, float ndcX, float ndcY, float aspect)
{
    if (!h) return;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return;
    char script[256];
    snprintf(script, sizeof(script),
             "from pymol.metal_pick import pick_at; pick_at(%f, %f, %f)",
             ndcX, ndcY, aspect);
    int blk = PAutoBlock(G);
    PyRun_SimpleString(script);
    if (PyErr_Occurred()) PyErr_Print();
    PAutoUnblock(G, blk);
}

// --- Surface pick (#614) ---

// The core behind the pick, or null when it must not be touched now: no
// instance, or a modal draw owns it (the Python path refuses then too,
// APIEnterNotModal in CmdSurfacePick).
static PyMOLGlobals *surfacePickGlobals(PyMOLHandle h)
{
    if (!h || PyMOL_GetModalDraw(INST(h))) return nullptr;
    return PyMOL_GetGlobals(INST(h));
}

int PyMOLBridge_SurfacePick(PyMOLHandle h, float sceneNdcX, float sceneNdcY,
                            int flags, float *out, int count)
{
    if (!out || count != 8) return 0;
    PyMOLGlobals *G = surfacePickGlobals(h);
    if (!G) return 0;

    SurfacePickRequest req;
    req.ndc_x = sceneNdcX;
    req.ndc_y = sceneNdcY;
    req.aspect = 0.f;                       // the scene's own (the letterboxed sub-rect)
    req.rep_mask = cSurfacePickRepMask;     // surface, cartoon, spheres, sticks
    req.objects = nullptr;                  // every enabled public molecule
    req.update = (flags & 1) != 0;          // may reach Python: main thread only

    SurfacePickHit hit;
    try {
        hit = ScenePickSurface(G, req);
    } catch (...) {
        // A failed grid allocation must not unwind into Swift; it is a miss.
        return 0;
    }
    if (!hit.hit) return 0;

    out[0] = hit.point[0];
    out[1] = hit.point[1];
    out[2] = hit.point[2];
    out[3] = hit.normal[0];
    out[4] = hit.normal[1];
    out[5] = hit.normal[2];
    out[6] = hit.depth;
    out[7] = hit.facing;
    return 1 | (hit.inside ? 2 : 0) | (hit.cap ? 4 : 0);
}

int PyMOLBridge_SurfacePickPrepare(PyMOLHandle h, int flags)
{
    PyMOLGlobals *G = surfacePickGlobals(h);
    if (!G) return 0;
    try {
        return ScenePickSurfacePrepare(G, cSurfacePickRepMask, nullptr,
                                       (flags & 1) != 0, true).accels;
    } catch (...) {
        return 0;
    }
}

int PyMOLBridge_SurfacePickRelease(PyMOLHandle h)
{
    PyMOLGlobals *G = surfacePickGlobals(h);
    if (!G) return 0;
    return ScenePickSurfaceRelease(G, cSurfacePickRepMask, nullptr).accels;
}

float PyMOLBridge_GetLetterboxAspect(PyMOLHandle h)
{
    if (!h) return 0.f;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0.f;
    auto *r = static_cast<pymol::RendererMetal *>(G->Renderer);
    return r ? r->letterboxAspect() : 0.f;
}

int PyMOLBridge_GridSize(PyMOLHandle h)
{
    if (!h) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    auto mode = SettingGet<GridMode>(G, cSetting_grid_mode);
    if (mode == GridMode::NoGrid) return 0;
    return SceneGetGridSize(G, mode);
}

char *PyMOLBridge_GetFeedback(PyMOLHandle h)
{
    if (!h) return nullptr;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return nullptr;

    // Use PAutoBlock + PyObject calls. The old PyRun_String(..., PyEval_GetGlobals(),
    // PyEval_GetLocals()) needed an active Python frame, which does not exist when
    // called from the C timer -> 'SystemError: frame does not exist' every tick.
    int blk = PAutoBlock(G);
    char *text = nullptr;
    PyObject *pymol = PyImport_ImportModule("pymol");
    if (pymol) {
        PyObject *cmd = PyObject_GetAttrString(pymol, "cmd");
        if (cmd) {
            PyObject *fb = PyObject_CallMethod(cmd, "_get_feedback", nullptr);
            if (fb) {
                if (PyList_Check(fb) && PyList_Size(fb) > 0) {
                    PyObject *sep = PyUnicode_FromString("\n");
                    PyObject *joined = PyUnicode_Join(sep, fb);
                    Py_XDECREF(sep);
                    if (joined) {
                        const char *str = PyUnicode_AsUTF8(joined);
                        if (str && str[0]) text = strdup(str);
                        Py_DECREF(joined);
                    }
                }
                Py_DECREF(fb);
            }
            Py_DECREF(cmd);
        }
        Py_DECREF(pymol);
    }
    if (PyErr_Occurred()) PyErr_Clear();
    PAutoUnblock(G, blk);
    return text;
}

void PyMOLBridge_FreeFeedback(char *str)
{
    free(str);
}

// --- Metal rendering ---

void PyMOLBridge_RenderMetal(PyMOLHandle h)
{
    if (!h) return;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return;

    SceneRenderMetal(G);
}

// Keep the Metal device + queue alive for the process lifetime: libpymol_core
// is built WITHOUT ARC, so RendererMetal::_device/_queue are non-retaining raw
// pointers (main_appkit holds them in long-lived view ivars; we hold them here).
// A locally-created queue would be released by ARC on return, leaving _queue
// dangling and crashing in beginFrame's [_queue commandBuffer].
static id<MTLDevice> g_metalDevice = nil;
static id<MTLCommandQueue> g_metalQueue = nil;

void PyMOLBridge_SetupMetalRenderer(PyMOLHandle h, void *mtkViewPtr)
{
    if (!h || !mtkViewPtr) return;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G || G->Renderer) return;   // idempotent: build the renderer once
    MTKView *v = (__bridge MTKView *)mtkViewPtr;
    // MetalFX upscaling (cSetting_metal_upscale) needs to write the drawable
    // texture from a compute/ML pass, so it can't be framebuffer-only. This is
    // benign for the normal render path (the final blit still works).
    v.framebufferOnly = NO;
    g_metalDevice = v.device ?: MTLCreateSystemDefaultDevice();
    g_metalQueue = [g_metalDevice newCommandQueue];
    G->HaveGUI = true;               // mirror main_appkit.mm:688
    G->Renderer = new pymol::RendererMetal(g_metalDevice, g_metalQueue);
}

static void syncClearColor(PyMOLGlobals* G, pymol::RendererMetal* renderer)
{
    const float* bg = ColorGet(G, SettingGetGlobal_color(G, cSetting_bg_rgb));
    int opaqueBg = SettingGetGlobal_b(G, cSetting_ray_opaque_background);
    if (bg) {
        renderer->clearColor(bg[0], bg[1], bg[2], opaqueBg ? 1.0f : 0.0f);
    }
}

int PyMOLBridge_RenderMetalFrame(PyMOLHandle h, void *mtkViewPtr,
                                 int width, int height, int airTick)
{
    if (!h || !mtkViewPtr) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    auto *renderer = static_cast<pymol::RendererMetal *>(G->Renderer);
    if (!renderer) return 0;
    MTKView *view = (__bridge MTKView *)mtkViewPtr;
    if (width < 1 || height < 1) return 0;

    // Keep PyMOL's window/scene-block size in sync with the actual drawable
    // (backing pixels). Without this the scene block stays at the default
    // 640x480, so mouse clicks/drags outside that region miss the Scene block
    // and never rotate/zoom — even though rendering fills the full viewport.
    // G->Option->winX/winY feed SceneRenderMetal's one-time OrthoReshape; set
    // them here (before SceneRenderMetal) so that reshape uses the real size.
    // Letterbox: when a loaded .pse asks for a specific viewport aspect, render
    // the scene into a centered sub-rect of that aspect (PyMOL reshaped to the
    // sub-rect so the projection matches), reproducing the session's saved
    // framing. The surrounding bars are the cleared background. 0 = fill.
    float lbAspect = renderer->letterboxAspect();
    int vpW = width, vpH = height, ox = 0, oy = 0;
    if (lbAspect > 0.0f && width > 0 && height > 0) {
        float winAspect = (float)width / (float)height;
        if (winAspect > lbAspect) { vpH = height; vpW = (int)(height * lbAspect + 0.5f); }
        else { vpW = width; vpH = (int)(width / lbAspect + 0.5f); }
        ox = (width - vpW) / 2;
        oy = (height - vpH) / 2;
    }

    static int s_lastVpW = 0, s_lastVpH = 0;
    if (vpW != s_lastVpW || vpH != s_lastVpH) {
        G->Option->winX = vpW;
        G->Option->winY = vpH;
        PyMOL_Reshape(INST(h), vpW, vpH, 0);
        s_lastVpW = vpW;
        s_lastVpH = vpH;
    }

    // Mirror main_appkit.mm drawInMTKView (805-869); ordering is load-bearing.
    // beginLiveFrame takes only the SIZE — the drawable is fetched below (#396).
    renderer->beginLiveFrame(width, height);
    renderer->setLetterboxOrigin(ox, oy);
    renderer->viewport(ox, oy, vpW, vpH);
    syncClearColor(G, renderer);
    // #685: on a dust-only tick the pre-check armed the renderer, which deferred
    // beginFrame. SceneRenderMetal makes the final call.
    renderer->setAirTickFrame(airTick != 0);
    if (!(airTick && SceneRenderMetalArmAirTick(G)))
        renderer->beginFrame();
    ImmBatch_SetActiveRenderer(renderer);
    PyMOL_PushValidContext(INST(h));
    SceneRenderMetal(G);
    PyMOL_PopValidContext(INST(h));
    ImmBatch_SetActiveRenderer(nullptr);

    // Now — with the whole scene already encoded into the offscreen targets —
    // ask for the drawable that only the final post pass needs. Any wait the
    // display server imposes has been overlapped with this frame's CPU encoding
    // instead of preceding it. Both properties must come from the same access
    // window; `currentRenderPassDescriptor` is derived from `currentDrawable`,
    // so a nil drawable means we simply present nothing this frame and endFrame
    // commits the offscreen work as-is.
    id<CAMetalDrawable> drawable = view.currentDrawable;
    MTLRenderPassDescriptor *passDesc =
        drawable ? view.currentRenderPassDescriptor : nil;
    if (drawable && passDesc)
        renderer->setPresentTarget(drawable, passDesc);
    renderer->endFrame();
    return (drawable && passDesc) ? 1 : 0;
}

int PyMOLBridge_MetalFramesInFlight(PyMOLHandle h)
{
    if (!h) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    auto *renderer = static_cast<pymol::RendererMetal *>(G->Renderer);
    return renderer ? renderer->framesInFlight() : 0;
}

int PyMOLBridge_GetMetalRaytrace(PyMOLHandle h)
{
    if (!h) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return 0;
    return SettingGetGlobal_b(G, cSetting_metal_raytrace) ? 1 : 0;
}

// Render one offscreen frame at the current (already-reshaped) size. path may be
// empty for a throwaway warm-up frame (no PNG written; just accumulates the
// ray-tracing geometry so the NEXT frame's beginFrame can build the AS).
static void renderOneOffscreen(PyMOLHandle h, PyMOLGlobals* G,
                               pymol::RendererMetal* renderer,
                               int width, int height, const std::string& path)
{
    renderer->beginOffscreen(width, height, path);
    syncClearColor(G, renderer);
    renderer->beginFrame();
    ImmBatch_SetActiveRenderer(renderer);
    PyMOL_PushValidContext(INST(h));
    SceneRenderMetal(G);
    PyMOL_PopValidContext(INST(h));
    ImmBatch_SetActiveRenderer(nullptr);
    renderer->endOffscreen();   // runs post chain, commits, blocks, writes PNG
}

void PyMOLBridge_SetFastPNG(int on)
{
    MyPNGSetFastWrite(on != 0);
}

void PyMOLBridge_RenderHiResPNG(PyMOLHandle h, const char* path,
                                int width, int height, int rayTraced)
{
    if (!h || !path || width < 1 || height < 1) return;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return;
    auto *renderer = static_cast<pymol::RendererMetal *>(G->Renderer);
    if (!renderer) return;

    // Save the live window/scene-block size so we can restore it afterward.
    // (The live RenderMetalFrame keys its reshape off these, so leaving them at
    // the hi-res size would desync the on-screen scene block.)
    int savedW = G->Option->winX;
    int savedH = G->Option->winY;

    // Ray-tracing control: -1 = WYSIWYG (leave the live setting), else force
    // ON/OFF for this export only, restoring the live setting afterward so the
    // on-screen view is unchanged.
    int savedRT = SettingGetGlobal_b(G, cSetting_metal_raytrace) ? 1 : 0;
    int desiredRT = (rayTraced < 0) ? savedRT : (rayTraced ? 1 : 0);
    if (desiredRT != savedRT)
        SettingSetGlobal_b(G, cSetting_metal_raytrace, desiredRT != 0);

    // Reshape PyMOL (projection + scene block) to the export resolution so the
    // scene is composed for that aspect, then render the full pipeline offscreen.
    G->Option->winX = width;
    G->Option->winY = height;
    PyMOL_Reshape(INST(h), width, height, 0);

    // The RT acceleration structure is built (in beginFrame) from the PREVIOUS
    // frame's recorded geometry, so with RT on render one throwaway frame first
    // and the real frame's beginFrame builds the AS from it. This used to be
    // skipped when the live view already had RT on, trusting the draw loop to
    // have kept the AS current — but the live loop may not have drawn since the
    // scene changed (headless PYMOL_AUTOEXPORT runs, an occluded or locked
    // screen), and the export's layout can differ from the live one: in
    // grid_mode the per-cell caster masks and cell rects (#478) must come from a
    // frame with THIS export's aspect. One extra offscreen frame per RT export is
    // cheap next to the trace itself, and makes the export WYSIWYG for RT.
    if (desiredRT == 1)
        renderOneOffscreen(h, G, renderer, width, height, std::string());

    renderOneOffscreen(h, G, renderer, width, height, std::string(path));

    // Restore the live RT setting + window size. The renderer's post targets
    // self-heal on the next setDrawable (drawable size != hi-res size → recreated).
    if (desiredRT != savedRT)
        SettingSetGlobal_b(G, cSetting_metal_raytrace, savedRT != 0);
    G->Option->winX = savedW;
    G->Option->winY = savedH;
    PyMOL_Reshape(INST(h), savedW, savedH, 0);
}

// #643: the core's _cmd.metal_png (the MCP capture_viewport tool) renders
// through this, so it gets exactly the Save Image / Export render. Main
// thread only, like every other core access in the app; and no renderer
// means a cold launch before the first live frame. Either way say no, so
// the caller falls back to the CPU tracer.
static int bridgeRenderHiResPNG(CPyMOL *I, const char *path, int width,
                                int height, int rayTraced)
{
    if (![NSThread isMainThread]) return 0;
    if (!I || !path || width < 1 || height < 1) return 0;
    PyMOLGlobals *G = PyMOL_GetGlobals(I);
    if (!G || !G->Renderer) return 0;
    PyMOLBridge_RenderHiResPNG(static_cast<PyMOLHandle>(I), path, width,
                               height, rayTraced);
    return 1;
}

// Rebuild any dirty object representations for the current frame/state on the
// CALLING thread. Movie export calls this on the main thread before dispatching
// the GPU render to a background queue: SceneUpdate can trigger
// ObjectMolecule::update() -> OrthoBusyFast -> PLockStatusAttempt, which calls
// into the Python C-API. Under _PYMOL_EMBEDDED, PAutoBlock is a no-op (the main
// thread owns the interpreter's GIL persistently), so that Python call is only
// safe on the main thread — doing it on the render queue corrupts the Python
// heap (SIGSEGV in _PyObject_Malloc). Running the rebuild here leaves the
// subsequent off-main SceneRenderMetal with clean reps and no Python touch.
void PyMOLBridge_UpdateScene(PyMOLHandle h)
{
    if (!h) return;
    PyMOLGlobals *G = PyMOL_GetGlobals(INST(h));
    if (!G) return;
    SceneUpdate(G, false);
}

// --- Getters ---

void *PyMOLBridge_GetGlobals(PyMOLHandle h)
{
    return h ? PyMOL_GetGlobals(INST(h)) : nullptr;
}

void *PyMOLBridge_GetRenderer(PyMOLHandle h)
{
    PyMOLGlobals *G = h ? PyMOL_GetGlobals(INST(h)) : nullptr;
    return G ? G->Renderer : nullptr;
}

} // extern "C"
