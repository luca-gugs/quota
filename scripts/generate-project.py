#!/usr/bin/env python3
"""Generate the dependency-free Xcode app + embedded WidgetKit project."""
import hashlib
import json
import pathlib
import plistlib

root = pathlib.Path(__file__).resolve().parents[1]
objects = {}
def uid(name): return hashlib.sha256(name.encode()).hexdigest()[:24].upper()
def add(key_name, isa, **fields):
    key = uid(key_name)
    objects[key] = dict(isa=isa, **fields)
    return key

def ref(path, kind):
    return add(path, 'PBXFileReference', path=path, lastKnownFileType=kind, sourceTree='<group>')

config = ref('Quota/Configuration/Shared.xcconfig', 'text.xcconfig')
shared = ref('Quota/Core/Snapshot.swift', 'sourcecode.swift')
parsing = ref('Quota/Core/UsageParsing.swift', 'sourcecode.swift')
alerts = ref('Quota/Core/LimitAlerts.swift', 'sourcecode.swift')
app = ref('Quota/App/QuotaApp.swift', 'sourcecode.swift')
providers = ref('Quota/App/Providers.swift', 'sourcecode.swift')
notifications = ref('Quota/App/Notifications.swift', 'sourcecode.swift')
widget = ref('Quota/Widget/QuotaWidget.swift', 'sourcecode.swift')
assets = ref('Quota/Assets.xcassets', 'folder.assetcatalog')
products = []
targets = []
for name, sources, extension in [('QuotaWidget', [widget, shared], True), ('Quota', [app, providers, notifications, shared, parsing, alerts], False)]:
    suffix = 'appex' if extension else 'app'
    product = add(name+'product', 'PBXFileReference', explicitFileType='wrapper.app-extension' if extension else 'wrapper.application', path=f'{name}.{suffix}', sourceTree='BUILT_PRODUCTS_DIR', includeInIndex=0)
    products.append(product)
    files = [add(name+s, 'PBXBuildFile', fileRef=s) for s in sources]
    phases = [add(name+'sources', 'PBXSourcesBuildPhase', buildActionMask=2147483647, files=files, runOnlyForDeploymentPostprocessing=0), add(name+'frameworks', 'PBXFrameworksBuildPhase', buildActionMask=2147483647, files=[], runOnlyForDeploymentPostprocessing=0)]
    dependencies = []
    if not extension:
        icon = add('Quotaassets', 'PBXBuildFile', fileRef=assets)
        phases.append(add('Quotaresources', 'PBXResourcesBuildPhase', buildActionMask=2147483647, files=[icon], runOnlyForDeploymentPostprocessing=0))
        embed = add('embed-widget', 'PBXBuildFile', fileRef=products[0], settings={'ATTRIBUTES': ['RemoveHeadersOnCopy']})
        phases.append(add('embed-phase','PBXCopyFilesBuildPhase', buildActionMask=2147483647, dstPath='', dstSubfolderSpec=13, files=[embed], name='Embed App Extensions', runOnlyForDeploymentPostprocessing=0))
        proxy = add('proxy','PBXContainerItemProxy',containerPortal=uid('project'),proxyType=1,remoteGlobalIDString=uid('QuotaWidgettarget'),remoteInfo='QuotaWidget')
        dependencies = [add('dependency','PBXTargetDependency',target=uid('QuotaWidgettarget'),targetProxy=proxy)]
    configs = []
    for mode in ['Debug', 'Release']:
        settings = dict(PRODUCT_NAME=name, PRODUCT_BUNDLE_IDENTIFIER='com.luca.Quota'+('.Widget' if extension else ''), INFOPLIST_FILE=f'Quota/Configuration/{name}-Info.plist', CODE_SIGN_ENTITLEMENTS=f'Quota/Configuration/{name}.entitlements', SDKROOT='macosx', SWIFT_OPTIMIZATION_LEVEL='-Onone' if mode=='Debug' else '-O', ENABLE_HARDENED_RUNTIME='YES', SKIP_INSTALL='YES' if extension else 'NO', APPLICATION_EXTENSION_API_ONLY='YES' if extension else 'NO')
        if not extension: settings['ASSETCATALOG_COMPILER_APPICON_NAME'] = 'AppIcon'
        configs.append(add(name+mode,'XCBuildConfiguration', baseConfigurationReference=config, buildSettings=settings, name=mode))
    configlist = add(name+'configs','XCConfigurationList', buildConfigurations=configs, defaultConfigurationIsVisible=0,defaultConfigurationName='Release')
    targets.append(add(name+'target','PBXNativeTarget',buildConfigurationList=configlist,buildPhases=phases,buildRules=[],dependencies=dependencies,name=name,productName=name,productReference=product,productType='com.apple.product-type.app-extension' if extension else 'com.apple.product-type.application'))
    info = dict(CFBundleIdentifier='$(PRODUCT_BUNDLE_IDENTIFIER)',CFBundleExecutable='$(EXECUTABLE_NAME)',CFBundleName=name,CFBundleDisplayName='Quota',CFBundlePackageType='XPC!' if extension else 'APPL',CFBundleShortVersionString='0.1.0',CFBundleVersion='1',LSMinimumSystemVersion='$(MACOSX_DEPLOYMENT_TARGET)',QuotaAppGroup='$(QUOTA_APP_GROUP)')
    if extension: info['NSExtension']={'NSExtensionPointIdentifier':'com.apple.widgetkit-extension'}
    else: info.update(NSPrincipalClass='NSApplication', LSUIElement=True, CFBundleURLTypes=[dict(CFBundleURLName='Quota settings',CFBundleURLSchemes=['quota'])])
    (root/f'Quota/Configuration/{name}-Info.plist').write_bytes(plistlib.dumps(info))
    # The companion runs the Codex CLI and reads Claude Code's login, which the sandbox forbids.
    # The widget only reads the shared snapshot and stays sandboxed.
    entitlements={'com.apple.security.application-groups':['$(QUOTA_APP_GROUP)']}
    if extension: entitlements['com.apple.security.app-sandbox']=True
    (root/f'Quota/Configuration/{name}.entitlements').write_bytes(plistlib.dumps(entitlements))
pg = add('products','PBXGroup',children=products,name='Products',sourceTree='<group>')
main = add('main','PBXGroup',children=[app,providers,notifications,widget,shared,parsing,alerts,assets,config,pg],sourceTree='<group>')
pc = [add('project'+m,'XCBuildConfiguration',buildSettings={},name=m) for m in ['Debug','Release']]
cl = add('project-config','XCConfigurationList',buildConfigurations=pc,defaultConfigurationIsVisible=0,defaultConfigurationName='Release')
project = add('project','PBXProject',attributes={'LastUpgradeCheck':'2640'},buildConfigurationList=cl,compatibilityVersion='Xcode 14.0',developmentRegion='en',hasScannedForEncodings=0,knownRegions=['en','Base'],mainGroup=main,productRefGroup=pg,projectDirPath='',projectRoot='',targets=targets)
def serialize(v):
    if isinstance(v,dict): return '{\n'+'\n'.join(f'{json.dumps(k)} = {serialize(x)};' for k,x in v.items())+'\n}'
    if isinstance(v,list): return '('+','.join(serialize(x) for x in v)+')'
    return json.dumps(v)
p = root/'Quota.xcodeproj'
p.mkdir(exist_ok=True)
(p/'project.pbxproj').write_text('// !$*UTF8*$!\n'+serialize(dict(archiveVersion=1,classes={},objectVersion=56,objects=objects,rootObject=project)))
