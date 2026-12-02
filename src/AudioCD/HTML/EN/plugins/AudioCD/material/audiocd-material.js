/**
 * AudioCD: "Audio CD" item on the Material Skin home page.
 * Loaded by the custom.js that the AudioCD plugin sets up. A click opens the plugin page in
 * Material's iframe dialog (same path as Extras items: dlg.open "iframe").
 * Everything is in one function, so it does not touch global names of other scripts.
 */
(function () {
    'use strict';

    var AUDIOCD_PAGE = "/plugins/AudioCD/index.html";
    var AUDIOCD_TITLE = "Audio CD";
    var WAIT_MS = 200;
    var WAIT_LIMIT = 300;

    function globalType(name) {
        try {
            return (0, eval)("typeof " + name);
        } catch (e) {
            return "undefined";
        }
    }

    function missingGlobals() {
        return ["bus", "app", "TOP_ID_PREFIX"].filter(function (name) { return "undefined" == globalType(name); });
    }

    function itemId() {
        return TOP_ID_PREFIX + "audiocd";
    }

    // Material opens "extra" items in an iframe dialog: bus.$emit("dlg.open", "iframe", url + "player=<id>", title, ...)
    function topItem() {
        return { id: itemId(), title: AUDIOCD_TITLE, icon: "album", type: "extra", url: AUDIOCD_PAGE + "?", weight: 96 };
    }

    function showOnHome(view) {
        if (!view.top.some(function (i) { return i.id == itemId(); })) {
            view.top.push(topItem());
        }
        if (view.isTop && view.history.length < 1) {
            view.items = view.topExtra && view.$store.state.detailedHomeItems.length > 0 && view.grid.use ? view.topExtra.concat(view.top) : view.top;
            view.layoutGrid(true);
        }
    }

    // Our item is not saved into the user's home page list.
    function patchView(view) {
        if (view.audiocdPatched) {
            return;
        }
        view.audiocdPatched = true;
        var originalSave = view.saveTopList;
        view.saveTopList = function () {
            var all = view.top;
            view.top = all.filter(function (i) { return i.id != itemId(); });
            originalSave.call(view);
            view.top = all;
        };
    }

    function attach(view) {
        patchView(view);
        showOnHome(view);
    }

    function findBrowseView(vm) {
        if (vm.initItems && vm.top) {
            return vm;
        }
        for (var i = 0; i < vm.$children.length; ++i) {
            var found = findBrowseView(vm.$children[i]);
            if (found) {
                return found;
            }
        }
        return undefined;
    }

    // For other scripts and the console: opens the page directly.
    window.audiocdOpen = function () {
        bus.$emit("dlg.open", "iframe", AUDIOCD_PAGE, AUDIOCD_TITLE);
    };

    function safeAttach(view) {
        try {
            attach(view);
        } catch (e) {
            console.warn("AudioCD: could not add the Audio CD item", e);
        }
    }

    function install() {
        if (window.audiocdMaterialInstalled) {
            return;
        }
        window.audiocdMaterialInstalled = true;
        bus.$on("homeScreenItems", function (view) {
            if (view.initItems && view.top) {
                safeAttach(view);
            }
        });
        var view;
        try {
            view = findBrowseView(app);
        } catch (e) {
            console.warn("AudioCD: Material view not found", e);
        }
        if (view) {
            safeAttach(view);
        }
    }

    function waitForMaterial(attempt) {
        var missing = missingGlobals();
        if (0 == missing.length) {
            install();
        } else if (attempt < WAIT_LIMIT) {
            setTimeout(function () { waitForMaterial(attempt + 1); }, WAIT_MS);
        } else {
            console.warn("AudioCD: Material Skin changed, the Audio CD item is disabled. Missing: " + missing.join(", "));
        }
    }

    waitForMaterial(0);
})();
