TARGET := iphone:clang:latest:14.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = VansonMod

VansonMod_RESOURCE_DIRS = Resources

PACKAGE_VERSION = $(shell grep -i "Version:" control | awk '{print $$2}')

VansonMod_FILES = \
	main.mm \
	src/core/VMAppDelegate.mm \
	src/core/VMRootViewController.mm \
	src/core/UpdateCore.cpp \
	src/core/ScriptCore.cpp \
	src/core/HookCore.cpp \
	src/memory/VMMemoryEngine.mm \
	src/memory/core/MemoryCore.cpp \
	src/ui/main/VMAppSelectViewController.mm \
	src/ui/main/VMModifierViewController.mm \
	src/ui/main/VMSettingsViewController.mm \
	src/ui/main/VMLockListViewController.mm \
	src/ui/main/VMLockListDataSource.mm \
	src/utils/managers/VMFavoriteManager.mm \
	src/ui/main/VMScriptViewController.mm \
	src/ui/main/VMScriptToolsViewController.mm \
	src/ui/main/VMGlobalBackupViewController.mm \
	src/ui/memory/VMHexEditorViewController.mm \
	src/ui/memory/VMHexRowEditorViewController.mm \
	src/ui/memory/VMMemoryBrowserViewController.mm \
	src/ui/memory/VMMemoryActionSheet.mm \
	src/ui/memory/VMStringEditorViewController.mm \
	src/ui/memory/VMStringMemorySession.mm \
	src/ui/memory/VMSignatureSearchViewController.mm \
	src/ui/memory/VMModuleListViewController.mm \
	src/ui/pointer/VMPointerSearchViewController.mm \
	src/ui/pointer/VMPointerLockCell.mm \
	src/ui/pointer/VMSignatureLockCell.mm \
	src/ui/pointer/VMSavedPointersViewController.mm \
	src/ui/pointer/VMPointerSessionListViewController.mm \
	src/ui/pointer/VMPointerVerifierViewController.mm \
	src/ui/pointer/VMItemEditViewController.mm \
	src/ui/patch/VMPatcherViewController.mm \
	src/ui/patch/VMRVAManagerCell.mm \
	src/ui/patch/VMBackupListViewController.mm \
	src/utils/managers/VMBackupManager.mm \
	src/utils/managers/BackupCore.mm \
	src/utils/managers/PointerCore.mm \
	src/memory/core/SessionCore.mm \
	src/utils/managers/PatchCore.mm \
	src/utils/managers/StorageCore.mm \
	src/utils/managers/VMLockManager.mm \
	src/utils/managers/VMPointerManager.mm \
	src/utils/managers/VMUpdateManager.mm \
	src/utils/managers/VMScriptManager.mm \
	src/utils/models/VMDataSession.mm \
	src/utils/models/VMPointerChain.mm \
	src/utils/models/VMRVAPatch.mm \
	src/utils/models/VMSignatureModel.mm \
	src/utils/models/VMScriptModel.mm \
	src/utils/helpers/VMLocalization.mm \
	src/utils/helpers/VMLanguageRefresh.mm \
	src/utils/helpers/VMUIHelper.mm \
	src/ui/common/VMFormSheetViewController.mm \
	src/utils/helpers/VMKeyboardAvoidance.mm \
	src/utils/helpers/VMShareHelper.mm \
	src/utils/helpers/VMIconHelper.mm \
	src/utils/helpers/VMStoragePathHelper.mm \
	src/utils/managers/LockCore.mm \
	src/utils/managers/VMLockEngine.mm \
	src/utils/helpers/LocalizationCore.cpp \
	src/utils/helpers/lang/Lang_EN.cpp \
	src/utils/helpers/lang/Lang_CN.cpp \
	src/utils/helpers/lang/Lang_TW.cpp \
	src/utils/helpers/lang/Lang_JA.cpp \
	src/utils/helpers/lang/Lang_KO.cpp \
	src/utils/helpers/lang/Lang_RU.cpp \
	src/utils/helpers/lang/Lang_ES.cpp \
	src/utils/helpers/lang/Lang_VI.cpp \
	src/utils/helpers/lang/Lang_PT.cpp \
	src/utils/helpers/lang/Lang_FR.cpp \
	src/utils/helpers/lang/Lang_DE.cpp \
	src/utils/helpers/lang/Lang_TH.cpp \
	src/utils/helpers/lang/Lang_AR.cpp \
	src/utils/managers/VMImportHandler.mm \
	src/core/SystemCore.cpp \
	src/core/VMDebugCore.cpp \
	src/core/VMDebugEngine.mm \
	src/core/AuditCore.cpp \
	src/ui/memory/VMWatchpointViewController.mm \
	src/ui/memory/VMProcessAuditViewController.mm \
	src/Agent/VMCoreAdapter.mm \
	src/Agent/VMToolDefinition.m \
	src/Agent/VMToolRegistry.mm \
	src/Agent/VMMiddleware.mm \
	src/Agent/VMJSONRPC.mm \
	src/Agent/VMMCPProtocol.m \
	src/Agent/VMMCPServer.mm \
	src/Agent/VMLANAddress.m \
	src/Agent/VMBudget.mm \
	src/Agent/VMElicitation.mm \
	src/Agent/VMAgentOrchestrator.mm \
	src/Agent/VMSkillDefinition.mm \
	src/Agent/VMSkillRegistry.mm \
	src/Agent/VMSkills/VMProbeEnvSkill.mm \
	src/Agent/VMSkills/VMLocateTargetSkill.mm \
	src/Agent/VMSkills/VMTraceWriteSkill.mm \
	src/Agent/VMSkills/VMDisasmSkill.mm \
	src/Agent/VMSkills/VMPtrAuditSkill.mm \
	src/Agent/VMSkills/VMVerifySkill.mm \
	src/Agent/VMSkills/VMSolidifySkill.mm \
	src/Agent/VMReportStore.mm \
	src/Agent/VMAuditLog.mm \
	src/Agent/VMKeychainHelper.mm \
	src/Agent/VMAgentSettings.mm \
	src/Agent/VMAgentConfigExporter.mm \
	src/Agent/VMDesktopLog.mm \
	src/Agent/Analysis/VMARM64Assembler.mm \
	src/Agent/Analysis/VMARM64CodeAnalyzer.mm \
	src/Agent/Analysis/VMMachOImage.mm \
	src/Agent/Analysis/VMRegisterSnapshot.mm \
	src/Agent/Analysis/VMIntegrityAudit.mm \
	src/Agent/Analysis/VMFrameworkDetector.mm \
	src/Agent/Toolbox/VMToolboxStore.mm \
	src/Agent/Toolbox/VMToolboxManager.mm \
	src/Agent/Reflection/VMBundleScriptScanner.mm \
	src/Agent/Reflection/VMObjCRuntime.mm \
	src/Agent/Reflection/VMSwiftMetadata.mm \
	src/Agent/Reflection/VMIL2CPPRuntime.mm \
	src/Agent/Reflection/VMUERuntime.mm \
	src/Agent/Script/VMJSScriptRunner.mm \
	src/Agent/CE/VMCESHandleTable.mm \
	src/Agent/CE/VMCEServerAdapter.mm \
	src/Agent/CE/VMCEServer.mm \
	src/AgentUI/VMAgentViewController.mm \
	src/AgentUI/VMMCPSettingsViewController.mm

# 依赖框架
VansonMod_FRAMEWORKS = UIKit CoreGraphics AVFoundation MobileCoreServices UniformTypeIdentifiers LinkPresentation JavaScriptCore Security
VansonMod_LIBRARIES = sqlite3 z
VansonMod_CFLAGS = -fobjc-arc -I. -Wno-error=\#warnings
ifeq ($(VM_LANGUAGE_TRACE),1)
VansonMod_CFLAGS += -DVM_LANGUAGE_TRACE=1
endif
VansonMod_CCFLAGS = -fvisibility=hidden -fvisibility-inlines-hidden -std=c++17 -I. -Wno-error=\#warnings

# 签名权限
VansonMod_CODESIGN_FLAGS = -SVansonMod.entitlements

include $(THEOS_MAKE_PATH)/application.mk

# TIPA（TrollStore）打包
# 独立目标：make tipa
# package 完成后自动触发；SKIP_TIPA=1 可跳过（保持原有行为）
TIP_OBJ_DIR := $(if $(THEOS_OBJ_DIR),$(THEOS_OBJ_DIR),.theos/obj)
TIP_VERSION := $(shell grep -i "Version:" control 2>/dev/null | awk '{print $$2}')
TIP_VERSION := $(if $(TIP_VERSION),$(TIP_VERSION),unknown)
TIP_OUTPUT := ./packages/$(APPLICATION_NAME)_v$(TIP_VERSION).tipa

.PHONY: tipa

tipa::
	@set -e; \
	APP=""; \
	for candidate in \
		".theos/_/Applications/$(APPLICATION_NAME).app" \
		".theos/_/var/jb/Applications/$(APPLICATION_NAME).app" \
		"$(TIP_OBJ_DIR)/$(APPLICATION_NAME).app" \
		"$(TIP_OBJ_DIR)/arm64/$(APPLICATION_NAME).app" \
		".theos/obj/debug/$(APPLICATION_NAME).app" \
		".theos/obj/$(APPLICATION_NAME).app"; do \
		if [ -d "$$candidate" ] && [ -f "$$candidate/Info.plist" ]; then APP="$$candidate"; break; fi; \
	done; \
	if [ -z "$$APP" ]; then \
		APP=$$(find .theos -type d -name "$(APPLICATION_NAME).app" 2>/dev/null | head -n 1); \
	fi; \
	if [ -z "$$APP" ]; then \
		echo "错误：找不到 $(APPLICATION_NAME).app，请先执行 make package"; \
		exit 1; \
	fi; \
	echo "使用 App Bundle: $$APP"; \
	rm -rf Payload; \
	mkdir -p Payload; \
	cp -R "$$APP" Payload/; \
	mkdir -p ./packages; \
	rm -f "$(TIP_OUTPUT)"; \
	zip -qry "$(TIP_OUTPUT)" Payload; \
	rm -rf Payload; \
	echo "TIPA 已生成: $(TIP_OUTPUT)"

# 打包脚本
after-package::
ifeq ($(SKIP_TIPA),1)
	@echo "跳过 TIPA..."
else
	@$(MAKE) --no-print-directory tipa
endif
