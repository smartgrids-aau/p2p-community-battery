%% AC-PV synchronization and gap reconstruction
% Purpose      Align measured and reconstructed AC generation for producer replay.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place in AC_PV_Preprocessing and run after the Huawei, Fronius,
%              Hoymiles and VRM API preprocessing stages.
% Input        Huawei_preprocessed.mat, Fronius_preprocessed.mat and
%              Hoymiles_preprocessed.mat from ac_pv_results. By default also
%              reads VRM_Preprocessing/api_results/VRM_API_preprocessed.mat.
% Output       ac_pv_results/AC_PV_synchronized.mat contains ACPV15 and the
%              complete-period simulation table ACPV15_sim. AC_PV_TimeShift.csv
%              reports the VRM timing diagnostic. AC_PV_VRMDelayAudit.csv lists
%              suspected delayed updates and their treatment. See AC_PV_Output_Index.csv.
%              Plot exports include the AC-IN/AC-OUT and Shed/Fence profiles and
%              AC_PV_Generation_Shares.png (connection points and inverters).
%              ThesisMetrics and StudyGapMethods hold the selected-period results,
%              including the core VRM quality counts and native month coverage.
%              thesis_results/AC_PV_synchronization.csv publishes the effective
%              study dates in local and UTC formats. Coverage in the MAT file
%              supplies the same start and exclusive end to the grid-meter audit.
%              FenceShare metrics compare Fence with all five VRM PV channels
%              on the same valid quarters during single-module operation.
%              Fronius metrics report original study coverage, reconstruction
%              and the archive label comparison over the effective study period.
%              Huawei coverage counts the original AC-IN energy values on that grid.
% Conventions  UTC quarter-hour starts, interval energy in kWh and mean power
%              in W. AC-IN is Huawei. AC-OUT comprises Fronius, Shed and Fence.
%              The diagnostic tests offsets without applying them to these data.
% Quality      Hoymiles event totals constrain the reconstructed profile.
%              Fronius missing quantities are estimated from nearby observations.
%              Raw VRM intervals are retained. Within accepted VRM delta gaps,
%              flagged delayed updates can be redistributed using adjacent days.
%              Completeness counts include flagged pre-recording assumptions.
% AI support   AI tools assisted with restructuring, documenting quality flags,
%              implementing the gap summaries, timing diagnostic and thesis-results
%              export, and revising the CSV index and diagnostic plots.

%% 1. Configuration and source selection
clearvars; close all; clc;
cfg.selectFilesAgain = true; % true: select each required stage output manually
cfg.periodMode = "manual"; % master study period; "auto" uses the actual common archive range
localZone = 'Europe/Vienna';
cfg.startDate = datetime(2025,10,1,'TimeZone',localZone);
cfg.endDate = datetime(2026,10,1,'TimeZone',localZone); % exclusive
cfg.timeStep_min = 15; % fixed by source resolution
cfg.reconstructGaps = true;
cfg.useVRM = true; % false reproduces original Huawei-only gap method
cfg.timeShiftMinutes = -60:15:60; % offsets added to local labels for comparison only
cfg.recoverPreRecording = true; % only returned positive deltas in whole pre-recording bins
cfg.vrmEnergyRelTol = 0.02; % maximum difference against known gap counter energy
cfg.vrmEnergyAbsTol_kWh = 0.020; % absolute tolerance for short gaps
cfg.vrmPowerAgreementRelTol = 0.15; % integrated absolute delta/power difference on shared support
cfg.vrmMinPowerCoverage = 0.90; % for using power as corroboration, not for delta availability
cfg.vrmMinGapEnergy_kWh = 0.05; % keep tiny gaps on established fallback method
cfg.vrmPreRecordingTol_kWh = 0.005; % maximum excess over initial recorded counter
% Delayed-counter timing check for accepted Shed/Fence VRM delta gaps.
cfg.repairDelayedVRM = true; % false: flag candidates but keep their original timing
cfg.delayMinZeroQuarters = 2; % consecutive provisional zeros before the returned delta
cfg.delayMinDelta_kWh = 0.050; % ignore small counter quantisation steps
cfg.delayPowerRatio = 3; % delta-implied mean power / reported quarter-hour power
cfg.delayMaxWindow_h = 3; % longer or partially covered windows go to review
cfg.delayDonorEnergyRelTol = 0.30; % each adjacent day's energy vs the window total
cfg.delayDonorShapeL1 = 0.40; % L1 distance between the two unit-sum power profiles
cfg.validateReconstruction = true;
cfg.writeCSV = true;
cfg.writeThesisResults = true; % publish after a successful run with writeFiles enabled
cfg.thesisResultsFolder = 'thesis_results'; % directory relative to the simulation project root
cfg.makePlots = true;
cfg.acLegendGapPx = 16; % Standalone AC-IN/AC-OUT export: gap from axes to legend, in figure pixels.
cfg.savePlots = true; % export the thesis figures when writing results
writeFiles = true; % canonical MAT and optional CSV
writeExcel = false;
cfg.maxFallbackEnergy_kWh = 0.020; % 20 Wh; only non-frozen gaps with valid zero Huawei reference
cfg.maxFallbackGap_hours = 2;
cfg.maxHoymilesPower_kW = [5 1]; % provisional anomaly guards, NOT inverter ratings
cfg.maxFroniusPower_kW = 4.5; % nominal AC, configurable review guard
cfg.froniusFitDays = 30; % either side of missing period
cfg.froniusClockMargin_h = 1; % matching local hours around the gap
cfg.minFitQuarters = 20;
cfg.minFitEnergy_kWh = 1; % Huawei training energy
cfg.maxFroniusGap_hours = 6; % do not extrapolate long missing quantities
cfg.minTestEnergy_kWh = 0.002;
cfg.testDurations_h = [1 2 6 12 24 72 168 336];
cfg.maxTestsPerDuration = 20;
% Exact expansion date not established: exclude October from fence validation.
cfg.fenceSingleModuleEnd = datetime(2026,10,1,'TimeZone',localZone);
cfg.fenceExpandedStart = datetime(2026,11,1,'TimeZone',localZone);
% Acknowledge the first observation commissioning proxy used upstream.
% Change dates in Hoymiles preprocessing/reconstruction methodology if better evidence exists.
cfg.acceptCommissioningProxy = true;
cfg.tol_s = 1e-4;
cfg.tol_kWh = 1e-8;
rng(42,'twister');
scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script in AC_PV_Preprocessing before running it.');
projectFolder = fileparts(scriptFolder);
outFolder = fullfile(scriptFolder,'ac_pv_results');
vrmFolder = fullfile(projectFolder,'VRM_Preprocessing','api_results');
assert(ismember(cfg.periodMode,["auto","manual"]) && cfg.timeStep_min==15, ...
    'Invalid period mode or resolution (must be 15 min).');
assert(cfg.acceptCommissioningProxy, ...
    'Upstream Hoymiles data use first observation as commissioning proxy. Confirm or revise upstream.');
sourceFiles = selectInputs(outFolder,vrmFolder,cfg.selectFilesAgain,cfg.useVRM);
fileH=sourceFiles{1}; fileF=sourceFiles{2}; fileM=sourceFiles{3};
fileV=sourceFiles{4};
nativeTimeUTC=NaT(0,1,'TimeZone','UTC');
if cfg.useVRM
    % Older VRM MAT files still supply the historical flags. Native coverage is
    % available when preprocessing has published the actual identification times.
    V=load(fileV,'-regexp','^(API15|ThesisNativeTimeUTC)$');
    if isfield(V,'ThesisNativeTimeUTC'), nativeTimeUTC=V.ThesisNativeTimeUTC; end
    assert(isfield(V,'API15'),'Select unified VRM preprocessed MAT.');
    API15=V.API15; clear V;
    checkGrid(API15.Time,900);
else
    API15=table(NaT(0,1,'TimeZone','UTC'),'VariableNames',{'Time'});
end
H = load(fileH,'Huawei15');
F = load(fileF,'-regexp','^(Fronius5|Fronius15|timestampPairs)$');
if ~isfield(F,'timestampPairs'), F.timestampPairs=table(); end % older archives
M = load(fileM,'HoymilesShed15','HoymilesFence15','UnresolvedGaps','RawShed','RawFence','automaticTimeRange');
assert(isfield(H,'Huawei15'),'Incorrect Huawei MAT file.');
assert(all(isfield(F,{'Fronius5','Fronius15'})),'Incorrect Fronius MAT file.');
assert(all(isfield(M,{'HoymilesShed15','HoymilesFence15','UnresolvedGaps','RawShed','RawFence','automaticTimeRange'})), ...
    'Incorrect Hoymiles MAT file.');
assert(M.automaticTimeRange,'Run Hoymiles_preprocessing.m with automaticTimeRange=true.');
% Normalize inverter IDs from earlier Hoymiles MAT files before matching gap rows.
gapNames=string(M.UnresolvedGaps.Inverter);
gapNames(ismember(gapNames,["Geraeteschuppen","Geräteschuppen"]))="Shed";
gapNames(gapNames=="Zaun")="Fence";
M.UnresolvedGaps.Inverter=gapNames;
Huawei15 = H.Huawei15; Fronius5Original = F.Fronius5;
Fronius15Original = F.Fronius15;
ShedOriginal = M.HoymilesShed15; FenceOriginal = M.HoymilesFence15;
checkGrid(Huawei15.Time,900); checkGrid(Fronius5Original.Time,300);
checkGrid(Fronius15Original.Time,900); checkGrid(ShedOriginal.Time,900); checkGrid(FenceOriginal.Time,900);
assert(isequal(Fronius5Original.Time(1:3:end),Fronius15Original.Time),'Fronius 5/15-min grids differ.');
assert(isequal(ShedOriginal.Time,FenceOriginal.Time),'Hoymiles grids differ.');
% Only complete, non-review Huawei readings are used as reference.
% Short uniform allocations are allowed, but disclosed in the validation report.
hValid = Huawei15.Complete & isfinite(Huawei15.pv_huawei_kWh) & Huawei15.pv_huawei_kWh>=0 & ...
    ~Huawei15.DSTReview & ~Huawei15.ResetReview & ~Huawei15.CounterConflict & ~Huawei15.PowerReview;
hRef = Huawei15.pv_huawei_kWh; hRef(~hValid) = NaN;
vs=vrmReference(API15,ShedOriginal.Time,"shed",cfg.maxHoymilesPower_kW(1),cfg);
vz=vrmReference(API15,FenceOriginal.Time,"fence",cfg.maxHoymilesPower_kW(2),cfg);

%% 2. Artificial-gap evaluation (does NOT change source data)
% Non-overlapping windows within each duration, deterministic random selection.
% Different durations may reuse data. The fence validation treats the
% original and expanded periods separately (October excluded). Ground truth is preprocessed (not raw), and
% includes flagged short/low-energy interpolation when necessary for coverage.
Validation = emptyValidation();
if cfg.validateReconstruction
    Validation = [validateHoymiles(ShedOriginal,Huawei15.Time,hRef,"Shed", ...
        true(height(ShedOriginal),1),cfg); ...
        validateHoymiles(FenceOriginal,Huawei15.Time,hRef,"Fence original", ...
        FenceOriginal.Time+minutes(15)<=cfg.fenceSingleModuleEnd,cfg); ...
        validateHoymiles(FenceOriginal,Huawei15.Time,hRef,"Fence expanded", ...
        FenceOriginal.Time>=cfg.fenceExpandedStart,cfg); ...
        validateFronius(Fronius5Original,Fronius15Original,Huawei15.Time,hRef,cfg,localZone)];
end
ValidationSummary = summarizeValidation(Validation);
disp(ValidationSummary);
% Paired artificial windows: identical local target and Huawei baseline as V1.
% The acceptance rule sees only the target window total, not its true profile.
VRMValidation=validateVRMWindows(Validation,ShedOriginal,FenceOriginal,vs,vz,cfg);
VRMValidationSummary=summarizeVRMWindows(VRMValidation);
disp(VRMValidationSummary);

%% 3. Reconstruct unresolved Hoymiles gaps, preserving measured gap totals
[Shed15,ShedAudit,ShedDelayAudit] = reconstructHoymiles(ShedOriginal,M.UnresolvedGaps, ...
    Huawei15.Time,hRef,"Shed",cfg.maxHoymilesPower_kW(1),cfg,vs);
[Fence15,FenceAudit,FenceDelayAudit] = reconstructHoymiles(FenceOriginal,M.UnresolvedGaps, ...
    Huawei15.Time,hRef,"Fence",cfg.maxHoymilesPower_kW(2),cfg,vz);
HoymilesGapAudit = [ShedAudit;FenceAudit];
VRMDelayAudit = [ShedDelayAudit;FenceDelayAudit];
fprintf('Suspected delayed VRM updates: %d; redistributed: %d.\n', ...
    height(VRMDelayAudit),nnz(VRMDelayAudit.Status=="Redistributed"));
if ~isempty(VRMDelayAudit), disp(VRMDelayAudit); end
% Full-source events, including any parts outside the requested output frame.
% A rejected zero-energy event still counts as pending until its timing is resolved.
method = HoymilesGapAudit.ReferenceMethod;
method(method=="None") = "Pending";
if isempty(method)
    GapMethodSummary = table(strings(0,1),strings(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
        'VariableNames',{'Inverter','Method','Events','Allocated_kWh','Pending_kWh'});
else
    [group,inverter,methodName] = findgroups(HoymilesGapAudit.Inverter,method);
    GapMethodSummary = table(inverter,methodName,splitapply(@numel,method,group), ...
        splitapply(@sum,HoymilesGapAudit.Allocated_kWh,group), ...
        splitapply(@sum,HoymilesGapAudit.Remaining_kWh,group), ...
        'VariableNames',{'Inverter','Method','Events','Allocated_kWh','Pending_kWh'});
end
disp(GapMethodSummary);
% Print the largest events first for comparison against the native counter audits.
largest = sortrows(HoymilesGapAudit,'Energy_kWh','descend');
disp(largest(1:min(10,height(largest)),{'Inverter','StartUTC','EndUTC','Energy_kWh', ...
    'ReferenceMethod','Allocated_kWh','Remaining_kWh','Status'}));
VRMRecoverySummary=table(["Shed";"Fence"], ...
    [nnz(ShedAudit.ReferenceMethod=="VRM delta");nnz(FenceAudit.ReferenceMethod=="VRM delta")], ...
    [nnz(ShedAudit.ReferenceMethod=="VRM power");nnz(FenceAudit.ReferenceMethod=="VRM power")], ...
    [sum(ShedAudit.Allocated_kWh(startsWith(ShedAudit.ReferenceMethod,"VRM"))); ...
     sum(FenceAudit.Allocated_kWh(startsWith(FenceAudit.ReferenceMethod,"VRM")))], ...
    [sum(ShedAudit.Allocated_kWh);sum(FenceAudit.Allocated_kWh)], ...
    'VariableNames',{'Inverter','VRMDeltaEvents','VRMPowerEvents','VRMAllocated_kWh','TotalAllocated_kWh'});
disp(VRMRecoverySummary);

%% 4. Reconstruct missing Fronius 5-minute energy quantities
% Keep known portions of incomplete quarters. Estimate ONLY missing 5-min
% slots; Huawei quarter-average power is assumed constant inside the quarter.
[Fronius5,Fronius15,FroniusGapAudit] = reconstructFronius(Fronius5Original, ...
    Fronius15Original,Huawei15.Time,hRef,cfg,localZone);
disp(FroniusGapAudit);

%% 5. Final common UTC grid (full quarters, no post-recording extrapolation)
% Huawei/Fronius define earliest available overlap. Hoymiles may be zero
% before first commissioning proxies, not after last recorded measurements.
% Interior unresolved intervals remain NaN. No rows are silently removed.
f5Finite = find(isfinite(Fronius5Original.pv_fronius_kWh));
assert(~isempty(f5Finite),'No known Fronius energy.');
first_s = max(posixtime(Huawei15.Time(1)),ceil(posixtime(Fronius5Original.Time(f5Finite(1)))/900)*900);
last_s = min([posixtime(Huawei15.Time(end))+900, ...
    floor((posixtime(Fronius5Original.Time(f5Finite(end)))+300)/900)*900, ...
    floor(posixtime(M.RawShed.Time(end))/900)*900, ...
    floor(posixtime(M.RawFence.Time(end))/900)*900]);
AutoStartUTC=datetime(first_s,'ConvertFrom','posixtime','TimeZone','UTC');
AutoEndUTCExclusive=datetime(last_s,'ConvertFrom','posixtime','TimeZone','UTC');
if cfg.periodMode=="manual"
    first_s = posixtime(cfg.startDate); last_s = posixtime(cfg.endDate);
end
fprintf('Automatic boundary range: %s to %s UTC (exclusive).\n', ...
    char(string(AutoStartUTC)),char(string(AutoEndUTCExclusive)));
if cfg.periodMode=="manual" && (first_s<posixtime(AutoStartUTC) || last_s>posixtime(AutoEndUTCExclusive))
    warning('Manual period extends beyond automatic boundary range. Unavailable data remain NaN.');
end
assert(last_s>first_s && mod(first_s,900)==0 && mod(last_s,900)==0,'Invalid common frame.');
Time = datetime((first_s:900:last_s-900)','ConvertFrom','posixtime','TimeZone','UTC');
[eh,ih] = alignValues(Time,Huawei15.Time,Huawei15.pv_huawei_kWh);
[ef,jf] = alignValues(Time,Fronius15.Time,Fronius15.FinalEnergy_kWh);
[es,js] = alignValues(Time,Shed15.Time,Shed15.FinalEnergy_kWh);
[ez,jz] = alignValues(Time,Fence15.Time,Fence15.FinalEnergy_kWh);
% Outside Hoymiles grid before commissioning only (inside grid already handled).
preS = js==0 & Time+minutes(15)<=M.RawShed.Time(1);
preZ = jz==0 & Time+minutes(15)<=M.RawFence.Time(1);
es(preS)=0; ez(preZ)=0;
% Pre-recording recovery is separate from known gap-energy conservation.
% Only full quarters strictly before first local observation are eligible.
% Never use the boundary quarter (would overlap locally measured energy).
[earlyS,EarlyS]=preRecording(API15,Time,M.RawShed,"shed",cfg.maxHoymilesPower_kW(1),cfg);
[earlyZ,EarlyZ]=preRecording(API15,Time,M.RawFence,"fence",cfg.maxHoymilesPower_kW(2),cfg);
PreRecordingAudit=[EarlyS;EarlyZ]; disp(PreRecordingAudit);
preProxyS=preS | alignedFlag(js,Shed15.FullyPreCommissioning);
preProxyZ=preZ | alignedFlag(jz,Fence15.FullyPreCommissioning);
useEarlyS=preProxyS & isfinite(earlyS) & earlyS>0;
useEarlyZ=preProxyZ & isfinite(earlyZ) & earlyZ>0;
es(useEarlyS)=earlyS(useEarlyS); ez(useEarlyZ)=earlyZ(useEarlyZ);
qH = alignedCode(ih,Huawei15.QualityCode); qS = alignedCode(js,Shed15.FinalQualityCode);
qZ = alignedCode(jz,Fence15.FinalQualityCode); qS(preS)=6; qZ(preZ)=6;
qS(useEarlyS)=11; qZ(useEarlyZ)=11; % code 11 = returned pre-recording delta
% Preserve original aligned values, including NaNs, separately from final values.
rawH=alignValues(Time,Huawei15.Time,Huawei15.pv_huawei_kWh);
rawF=alignValues(Time,Fronius15Original.Time,Fronius15Original.pv_fronius_kWh);
rawS=alignValues(Time,ShedOriginal.Time,ShedOriginal.pv_hoymiles_kWh);
rawZ=alignValues(Time,FenceOriginal.Time,FenceOriginal.pv_hoymiles_kWh);
recF = alignedFlag(jf,Fronius15.ReferenceReconstructed);
recS = alignedFlag(js,Shed15.ReferenceReconstructed); recZ = alignedFlag(jz,Fence15.ReferenceReconstructed);
fallS = alignedFlag(js,Shed15.FallbackInterpolated); fallZ = alignedFlag(jz,Fence15.FallbackInterpolated);
reviewH = ih==0 | ~alignedFlag(ih,hValid);
reviewF = jf==0 | alignedFlag(jf,Fronius15.Review);
firstCounterReview = alignedFlag(js,Shed15.FirstCounterBoundary) | alignedFlag(jz,Fence15.FirstCounterBoundary);
ACPV15 = table(Time,eh,ef,es,ez,eh,ef+es+ez,eh+ef+es+ez, ...
    'VariableNames',{'Time','pv_huawei_kWh','pv_fronius_kWh','pv_hoymiles_shed_kWh', ...
    'pv_hoymiles_fence_kWh','pv_ac_in_kWh','pv_ac_out_kWh','pv_ac_total_kWh'});
for k=2:8
    name=ACPV15.Properties.VariableNames{k}; ACPV15.(strrep(name,'_kWh','_W'))=4000*ACPV15.(name);
end
% Fronius codes: 0 unresolved; 1 direct; 2 redistributed; 3 imputed;
% 4 reference-based. Separate flags retain mixed-bin provenance.
qF=ones(size(jf)); qF(alignedFlag(jf,Fronius15.Redistributed))=2;
qF(alignedFlag(jf,Fronius15.Imputed))=3; qF(recF)=4; qF(~isfinite(ef))=0;
ACPV15.QualityFronius=qF;
ACPV15.HuaweiOriginal_kWh=rawH; ACPV15.FroniusOriginal_kWh=rawF;
ACPV15.ShedOriginal_kWh=rawS; ACPV15.FenceOriginal_kWh=rawZ;
ACPV15.PreCommissioningShed=preS | alignedFlag(js,Shed15.PreCommissioning);
ACPV15.PreCommissioningFence=preZ | alignedFlag(jz,Fence15.PreCommissioning);
ACPV15.PreRecordingRecoveredShed=useEarlyS; ACPV15.PreRecordingRecoveredFence=useEarlyZ;
% Zero proxy bins after the first VRM evidence of generation are not confirmed
% pre-commissioning. Keep numerical zeros for continuity, explicitly flag them.
ACPV15.PreRecordingAssumedZeroShed=preProxyS & ~useEarlyS & ...
    Time>=EarlyS.FirstEarlierReturnedUTC;
ACPV15.PreRecordingAssumedZeroFence=preProxyZ & ~useEarlyZ & ...
    Time>=EarlyZ.FirstEarlierReturnedUTC;
assert(abs(sum(es(useEarlyS))-EarlyS.RecoveredInOutput_kWh)<cfg.tol_kWh && ...
    abs(sum(ez(useEarlyZ))-EarlyZ.RecoveredInOutput_kWh)<cfg.tol_kWh, ...
    'Pre-recording recovery ledger mismatch.');
ACPV15.PreCommissioningShed(useEarlyS|ACPV15.PreRecordingAssumedZeroShed)=false;
ACPV15.PreCommissioningFence(useEarlyZ|ACPV15.PreRecordingAssumedZeroFence)=false;
ACPV15.VRMDeltaReconstructedShed=alignedFlag(js,Shed15.VRMDeltaReconstructed);
ACPV15.VRMDeltaReconstructedFence=alignedFlag(jz,Fence15.VRMDeltaReconstructed);
ACPV15.VRMPowerReconstructedShed=alignedFlag(js,Shed15.VRMPowerReconstructed);
ACPV15.VRMPowerReconstructedFence=alignedFlag(jz,Fence15.VRMPowerReconstructed);
ACPV15.HuaweiReconstructedShed=alignedFlag(js,Shed15.HuaweiReconstructed);
ACPV15.HuaweiReconstructedFence=alignedFlag(jz,Fence15.HuaweiReconstructed);
% Within each flagged gap, the signed changes sum to zero. A suspect interval
% without an adjustment keeps the original allocation for review.
for device=["Shed","Fence"]
    if device=="Shed", source=Shed15; map=js; else, source=Fence15; map=jz; end
    ACPV15.("VRMDelaySuspect"+device)=alignedFlag(map,source.VRMDelaySuspect);
    ACPV15.("VRMDelayAdjusted"+device)=alignedFlag(map,source.VRMDelayAdjusted);
    ACPV15.("VRMDelayChange_"+device+"_kWh")=alignedCode(map,source.VRMDelayChange_kWh);
end
ACPV15.QualityHuawei=qH; ACPV15.QualityShed=qS; ACPV15.QualityFence=qZ;
% Preserve aligned VRM comparison quantities, never substitute them elsewhere.
for inv=["huawei","fronius","shed","fence"]
    if inv=="huawei", cap=16.5; elseif inv=="fronius", cap=cfg.maxFroniusPower_kW;
    elseif inv=="shed", cap=cfg.maxHoymilesPower_kW(1); else, cap=cfg.maxHoymilesPower_kW(2); end
    ref=vrmReference(API15,Time,inv,cap,cfg);
    ACPV15.("vrm_pv_"+inv+"_kWh")=ref.delta;
    ACPV15.("vrm_pv_"+inv+"_QualityCode")=ref.q;
    ACPV15.("vrm_pv_"+inv+"_W")=4000*ref.power;
end
ACPV15.FroniusOriginalValid5minCount=alignedCode(jf,Fronius15.Valid5minCount);
ACPV15.FroniusOriginalImputed=alignedFlag(jf,Fronius15.Imputed);
ACPV15.FroniusOriginalRedistributed=alignedFlag(jf,Fronius15.Redistributed);
ACPV15.ReferenceReconstructedFronius=recF; ACPV15.ReferenceReconstructedShed=recS;
ACPV15.ReferenceReconstructedFence=recZ;
ACPV15.FallbackInterpolatedShed=fallS; ACPV15.FallbackInterpolatedFence=fallZ;
ACPV15.FallbackInterpolated=fallS|fallZ;
ACPV15.Reconstructed=recF|recS|recZ|fallS|fallZ|useEarlyS|useEarlyZ;
ACPV15.HuaweiReview=reviewH; ACPV15.FroniusReview=reviewF;
ACPV15.FirstCounterBoundaryReview=firstCounterReview;
ACPV15.Complete=all(isfinite([eh ef es ez]),2);
% Includes mixed first quarters if any seconds precede the first local reading.
% Accepted earlier VRM deltas have already been removed from the proxy flags.
ACPV15.UsesPreRecordingAssumption = ACPV15.PreCommissioningShed | ACPV15.PreCommissioningFence | ...
    ACPV15.PreRecordingAssumedZeroShed | ACPV15.PreRecordingAssumedZeroFence;
ACPV15.CompleteWithoutPreRecordingAssumption = ACPV15.Complete & ~ACPV15.UsesPreRecordingAssumption;
ACPV15.ShedReview=alignedFlag(js,Shed15.CounterCorrected | Shed15.ShortPositiveGap | Shed15.LowEnergyGap) | recS | fallS;
ACPV15.FenceReview=alignedFlag(jz,Fence15.CounterCorrected | Fence15.ShortPositiveGap | Fence15.LowEnergyGap) | recZ | fallZ;
ACPV15.Review=reviewH|reviewF|firstCounterReview|ACPV15.ShedReview|ACPV15.FenceReview| ...
    recF|ACPV15.PreCommissioningShed|ACPV15.PreCommissioningFence|useEarlyS|useEarlyZ| ...
    ACPV15.PreRecordingAssumedZeroShed|ACPV15.PreRecordingAssumedZeroFence|~ACPV15.Complete;
ACPV15.Estimated=ACPV15.Reconstructed | alignedFlag(ih,Huawei15.Imputed) | ...
    ACPV15.FroniusOriginalImputed | ACPV15.FroniusOriginalRedistributed | ...
    alignedFlag(js,Shed15.ShortPositiveGap | Shed15.LowEnergyGap) | ...
    alignedFlag(jz,Fence15.ShortPositiveGap | Fence15.LowEnergyGap);
% Verify that originally complete observed values were not overwritten.
orig=[rawH rawF rawS rawZ]; final=[eh ef es ez]; valid=isfinite(orig);
% Explicitly exempt only assumed-zero pre-recording bins, never observations.
valid(useEarlyS,3)=false; valid(useEarlyZ,4)=false;
assert(all(abs(final(valid)-orig(valid))<cfg.tol_kWh),'Original complete energy changed.');
assert(all(final(isfinite(final))>=0),'Negative PV energy.');
sourceNames=["Huawei";"Fronius";"Shed";"Fence"];
A=[eh ef es ez]; R=[false(height(ACPV15),1) recF (recS|fallS|useEarlyS) (recZ|fallZ|useEarlyZ)];
Summary=table(sourceNames,sum(isfinite(A),1)',sum(~isfinite(A),1)', ...
    sum(A,1,'omitnan')',sum(R,1)', ...
    'VariableNames',{'Inverter','CompleteIntervals','UnresolvedIntervals','KnownFinalEnergy_kWh','ReconstructedIntervals'});
fprintf('\nCommon grid %s to %s UTC (exclusive), %d intervals; %d complete, %d incomplete.\n', ...
    char(string(Time(1))),char(string(Time(end)+minutes(15))),height(ACPV15),nnz(ACPV15.Complete),nnz(~ACPV15.Complete));
Summary.FallbackIntervals=[0;0;nnz(fallS);nnz(fallZ)];
Summary.VRMReconstructedIntervals=[0;0;nnz(ACPV15.VRMDeltaReconstructedShed|ACPV15.VRMPowerReconstructedShed); ...
    nnz(ACPV15.VRMDeltaReconstructedFence|ACPV15.VRMPowerReconstructedFence)];
Summary.PreRecordingRecoveredIntervals=[0;0;nnz(useEarlyS);nnz(useEarlyZ)];
Summary.PreRecordingRecovered_kWh=[0;0;sum(es(useEarlyS));sum(ez(useEarlyZ))];
Summary.PreCommissioningBins=[0;0;nnz(ACPV15.PreCommissioningShed);nnz(ACPV15.PreCommissioningFence)];
Summary.Complete_pct=100*Summary.CompleteIntervals/height(ACPV15);
% Full-source ledger: distinct from the chosen output period.
GapEnergyAudit=table(["Shed";"Fence"], ...
    [sum(ShedAudit.Energy_kWh);sum(FenceAudit.Energy_kWh)], ...
    [sum(ShedAudit.Allocated_kWh);sum(FenceAudit.Allocated_kWh)], ...
    [sum(ShedAudit.Remaining_kWh);sum(FenceAudit.Remaining_kWh)], ...
    'VariableNames',{'Inverter','FullSourceGapEnergy_kWh','FullSourceAllocated_kWh','FullSourcePending_kWh'});
GapEnergyAudit.Residual_kWh=GapEnergyAudit.FullSourceGapEnergy_kWh- ...
    GapEnergyAudit.FullSourceAllocated_kWh-GapEnergyAudit.FullSourcePending_kWh;
assert(all(abs(GapEnergyAudit.Residual_kWh)<cfg.tol_kWh),'Full-source gap energy ledger mismatch.');
inS=Shed15.Time>=Time(1) & Shed15.Time<Time(end)+minutes(15);
inZ=Fence15.Time>=Time(1) & Fence15.Time<Time(end)+minutes(15);
GapEnergyAudit.AllocatedInOutputPeriod_kWh=[ ...
    sum(Shed15.ReferenceAddedEnergy_kWh(inS)+Shed15.FallbackAddedEnergy_kWh(inS)); ...
    sum(Fence15.ReferenceAddedEnergy_kWh(inZ)+Fence15.FallbackAddedEnergy_kWh(inZ))];
GapEnergyAudit.AllocatedOutsideOutputPeriod_kWh=GapEnergyAudit.FullSourceAllocated_kWh- ...
    GapEnergyAudit.AllocatedInOutputPeriod_kWh;
disp(GapEnergyAudit);
Unresolved=ACPV15(~ACPV15.Complete,{'Time','pv_huawei_kWh','pv_fronius_kWh','pv_hoymiles_shed_kWh','pv_hoymiles_fence_kWh'});
Coverage=table(Time(1),Time(end)+minutes(15),AutoStartUTC,AutoEndUTCExclusive, ...
    height(ACPV15),nnz(ACPV15.Complete),nnz(~ACPV15.Complete),100*mean(ACPV15.Complete), ...
    nnz(ACPV15.Reconstructed),nnz(ACPV15.Estimated),nnz(ACPV15.Review), ...
    'VariableNames',{'StartUTC','EndUTCExclusive','AutoStartUTC','AutoEndUTCExclusive', ...
    'ExpectedBins','CompleteBins','UnresolvedBins','Complete_pct','ReconstructedBins','EstimatedBins','ReviewBins'});
Coverage.PreRecordingAssumptionBins=nnz(ACPV15.UsesPreRecordingAssumption);
Coverage.CompleteWithoutPreRecordingAssumptionBins=nnz(ACPV15.CompleteWithoutPreRecordingAssumption);
Daily=periodReport(ACPV15,localZone,'day'); Monthly=periodReport(ACPV15,localZone,'month');
Metadata=struct('Version','December 2026','TimeZone','UTC','TimestampConvention','Interval start', ...
    'IntervalSeconds',900,'EnergyUnit','kWh','PowerUnit','W', ...
    'AC_IN',"Huawei",'AC_OUT',["Fronius","Shed","Fence"], ...
    'CommissioningBasis','First local observation proxy, earlier returned VRM deltas recovered separately; unrecovered initial offset remains unknown', ...
    'InitialCounter_kWh',[M.RawShed.CounterRaw_kWh(1),M.RawFence.CounterRaw_kWh(1)], ...
    'PeriodMode',cfg.periodMode,'SourceFiles',{sourceFiles});
% Do not publish a ready-to-simulate dataset if any requested bin is incomplete.
ACPV15_sim=ACPV15([],:); if all(ACPV15.Complete), ACPV15_sim=ACPV15; end
% Cross-source comparison only on original complete, non-proxy observations.
% Results are descriptive, not independent sensor calibration.
cleanH=alignedFlag(ih,hValid);
cleanF=alignedFlag(jf,Fronius15Original.Complete & ~Fronius15Original.Imputed & ...
    ~Fronius15Original.Redistributed & ~Fronius15Original.DSTReview & ...
    ~Fronius15Original.OverlapReview & ~Fronius15Original.DurationReview & ~Fronius15Original.PowerReview);
cleanS=alignedFlag(js,ShedOriginal.Complete & ~ShedOriginal.PreCommissioning & ...
    ~ShedOriginal.FirstCounterBoundary & ~ShedOriginal.CounterCorrected);
cleanZ=alignedFlag(jz,FenceOriginal.Complete & ~FenceOriginal.PreCommissioning & ...
    ~FenceOriginal.FirstCounterBoundary & ~FenceOriginal.CounterCorrected);
ReferenceComparison=compareSources(API15,Time,orig,[cleanH cleanF cleanS cleanZ],cfg);
disp(ReferenceComparison);
% Use original local data only. Huawei contributes adjacent counter differences,
% Fronius regular direct records, and Hoymiles complete post-recording quarters
% without corrected counters or flagged positive/low-energy gap allocations.
timingEligible=[cleanH & qH==1, cleanF, ...
    cleanS & ~alignedFlag(js,ShedOriginal.ShortPositiveGap | ShedOriginal.LowEnergyGap), ...
    cleanZ & ~alignedFlag(jz,FenceOriginal.ShortPositiveGap | FenceOriginal.LowEnergyGap)];
TimeShiftAudit=compareTimeShifts(API15,Time,orig,timingEligible,cfg,localZone);
if cfg.useVRM
    fprintf('VRM timing check: zero offset and lowest MAE on matched quarters (Wh).\n');
    disp(TimeShiftAudit(TimeShiftAudit.Period=="Overall" & ...
        (TimeShiftAudit.Shift_min==0 | TimeShiftAudit.IsMinimum),:));
end
[ThesisMetrics,StudyGapMethods]=thesisReport(ACPV15,Shed15(inS,:),Fence15(inZ,:), ...
    Fronius5,Monthly,Coverage,TimeShiftAudit,HoymilesGapAudit,GapEnergyAudit,API15,nativeTimeUTC,M.RawFence.Time(1),F.timestampPairs,cfg);
disp(Summary); disp(Coverage); disp(Monthly);
fprintf('Hoymiles logging-gap allocation in the selected output period:\n');
disp(StudyGapMethods);
disp(ThesisMetrics(ismember(ThesisMetrics.Key,["HuaweiCompleteQuarters","HuaweiMissingQuarters"]),{'Key','Display','Unit','Context'}));
disp(ThesisMetrics(startsWith(ThesisMetrics.Key,"FenceShare"),{'Key','Display','Unit','Context'}));
disp(ThesisMetrics(startsWith(ThesisMetrics.Key,"Fronius"),{'Key','Display','Unit','Context'}));
disp(ThesisMetrics(startsWith(ThesisMetrics.Key,"VRMCore") | startsWith(ThesisMetrics.Key,"VRMNative"), ...
    {'Key','Display','Unit','Context'}));
if ~isempty(Unresolved), disp(Unresolved(1:min(20,height(Unresolved)),:)); end
fprintf('Review rows: Huawei %d; Fronius %d; first counter boundary %d.\n', ...
    nnz(reviewH),nnz(reviewF),nnz(firstCounterReview));
if any(~ACPV15.Complete), warning('Incomplete ACPV15 rows remain. Do not silently use zero or omit these rows in ESS simulation.'); end
if any(ACPV15.Review), warning('Review flags remain, including timestamp/DST or first counter boundary. Numeric completeness is not accuracy.'); end

%% 6. Diagnostics and output
if cfg.makePlots
    % Use the full native grid so events outside the simulation year remain visible.
    plotFroniusGaps(Fronius5,FroniusGapAudit,localZone);
    if ~isempty(TimeShiftAudit), plotTimeShiftAudit(TimeShiftAudit); end
    recoveryFigure=figure('Name','AC-PV reconstruction and synchronization','Color','w', ...
        'Units','pixels','Position',[40 40 1600 900]);
    drawGenerationPanels(recoveryFigure,ACPV15,localZone,cfg,["AC","shed","fence"],6,1);
    if ~isempty(ValidationSummary)
        figure('Name','Artificial-gap validation','Color','w','Units','pixels','Position',[40 40 1600 900]); tiledlayout(1,2);
        nexttile(1); hold on; nexttile(2); hold on;
        for name=unique(ValidationSummary.Inverter,'stable')'
            m=ValidationSummary.Inverter==name & ValidationSummary.Tests>0;
            nexttile(1); plot(ValidationSummary.Duration_hours(m),ValidationSummary.MAE_W(m),'-o','DisplayName',char(name));
            nexttile(2); plot(ValidationSummary.Duration_hours(m),ValidationSummary.RMSE_W(m),'-o','DisplayName',char(name));
        end
        nexttile(1); set(gca,'XScale','log'); xlabel('Gap duration [h]'); ylabel('Mean window MAE [W]'); grid on; legend('show');
        nexttile(2); set(gca,'XScale','log'); xlabel('Gap duration [h]'); ylabel('Mean window RMSE [W]'); grid on; legend('show');
    end
end
if cfg.makePlots
    monthlyFigure=figure('Name','AC-PV monthly energy and coverage','Color','w','Units','pixels','Position',[40 40 1600 900]);
    monthlyLayout=tiledlayout(monthlyFigure,2,1,'Padding','loose','TileSpacing','compact');
    months=(1:height(Monthly))';
    monthlyEnergy=[Monthly.AC_IN_kWh,Monthly.AC_OUT_kWh];
    energyAxes=nexttile(monthlyLayout);
    bar(energyAxes,months,monthlyEnergy,0.72,'stacked');
    % Headroom is based on the full AC-IN + AC-OUT stack.
    peakEnergy=max(sum(monthlyEnergy,2,'omitnan'));
    ylim(energyAxes,[0 max(1,1.15*peakEnergy)]);
    ylabel(energyAxes,'Energy [kWh/month]');
    monthlyLegend=legend(energyAxes,'AC-IN','AC-OUT','FontSize',18,'Orientation','horizontal');
    monthlyLegend.Layout.Tile='north';
    coverageAxes=nexttile(monthlyLayout);
    bar(coverageAxes,months,Monthly.Coverage_pct,0.72);
    ylim(coverageAxes,[0 115]); yticks(coverageAxes,0:25:100);
    ylabel(coverageAxes,'Coverage [%]');
    % Both panels share the same month positions, with half a slot at each end.
    shownMonths=months(1:ceil(numel(months)/12):end);
    for ax=[energyAxes coverageAxes]
        ax.FontSize=2*ax.FontSize; grid(ax,'on');
        xlim(ax,[0.5 numel(months)+0.5]); xticks(ax,shownMonths);
    end
    xticklabels(energyAxes,{});
    monthDates=Monthly.PeriodStartLocal(shownMonths); monthDates.Format='MMM yyyy';
    xticklabels(coverageAxes,string(monthDates)); xtickangle(coverageAxes,30);
end
if writeFiles
    if ~isfolder(outFolder), mkdir(outFolder); end
    tables={ACPV15,Summary,HoymilesGapAudit,FroniusGapAudit,ValidationSummary,Validation,Coverage,Daily,Monthly,Unresolved,GapEnergyAudit,VRMRecoverySummary,PreRecordingAudit,VRMValidation,VRMValidationSummary,ReferenceComparison,GapMethodSummary,TimeShiftAudit,VRMDelayAudit};
    names={'AC_PV_15min','AC_PV_Summary','AC_PV_HoymilesGapAudit','AC_PV_FroniusGapAudit', ...
        'AC_PV_Validation','AC_PV_ValidationWindows','AC_PV_Coverage','AC_PV_Daily','AC_PV_Monthly','AC_PV_Unresolved','AC_PV_GapEnergyAudit','AC_PV_VRMRecoverySummary','AC_PV_PreRecordingAudit','AC_PV_VRMValidationWindows','AC_PV_VRMValidation','AC_PV_ReferenceComparison','AC_PV_GapMethods','AC_PV_TimeShift','AC_PV_VRMDelayAudit'};
    variables = ["ACPV15";"Summary";"HoymilesGapAudit";"FroniusGapAudit";"ValidationSummary"; ...
        "Validation";"Coverage";"Daily";"Monthly";"Unresolved"; ...
        "GapEnergyAudit";"VRMRecoverySummary";"PreRecordingAudit";"VRMValidation";"VRMValidationSummary"; ...
        "ReferenceComparison";"GapMethodSummary";"TimeShiftAudit";"VRMDelayAudit"];
    tables(end+1:end+2)={StudyGapMethods,ThesisMetrics};
    names(end+1:end+2)={'AC_PV_StudyGapMethods','AC_PV_ThesisMetrics'};
    variables=[variables;"StudyGapMethods";"ThesisMetrics"];
    OutputIndex = table(string(names(:))+".csv",variables,cellfun(@height,tables(:)), ...
        repmat(cfg.writeCSV,numel(tables),1),'VariableNames',{'File','MATVariable','Rows','CSVEnabled'});
    % Save all existing downstream fields alongside the run-specific index.
    save(fullfile(outFolder,'AC_PV_synchronized.mat'),'ACPV15','ACPV15_sim','Huawei15','Fronius5Original','Fronius15Original', ...
        'Fronius5','Fronius15','ShedOriginal','FenceOriginal','Shed15','Fence15','HoymilesGapAudit', ...
        'FroniusGapAudit','Validation','ValidationSummary','Summary','Coverage','Daily','Monthly', ...
        'Unresolved','GapEnergyAudit','Metadata','cfg','fileH','fileF','fileM','fileV', ...
        'VRMRecoverySummary','PreRecordingAudit','VRMValidation','VRMValidationSummary','ReferenceComparison','GapMethodSummary','TimeShiftAudit','VRMDelayAudit','StudyGapMethods','ThesisMetrics','OutputIndex','-v7.3');
    if cfg.writeCSV
        writetable(OutputIndex,fullfile(outFolder,'AC_PV_Output_Index.csv'));
        for k=1:numel(tables), writetable(utcText(tables{k}),fullfile(outFolder,[names{k} '.csv'])); end
    end
    if writeExcel
        xls=fullfile(outFolder,'AC_PV_synchronized.xlsx');
        if isfile(xls), delete(xls); end
        for k=1:numel(tables), writetable(utcText(tables{k}),xls,'Sheet',names{k}); end
    end
    if cfg.makePlots && cfg.savePlots
        figs=findall(groot,'Type','figure');
        for k=1:numel(figs)
            nm=regexprep(figs(k).Name,'[^a-zA-Z0-9]+','_');
            try
                if figs(k)~=monthlyFigure
                    set(findall(figs(k),'Type','legend'),'FontSize',9);
                end
                savefig(figs(k),fullfile(outFolder,[nm '.fig']));
                exportgraphics(figs(k),fullfile(outFolder,[nm '.png']),'Resolution',200);
            catch ME
                warning('Plot export failed (%s): %s',nm,ME.message);
            end
        end
    end
    if cfg.savePlots
        exportGenerationPanels(ACPV15,localZone,cfg,"AC", ...
            outFolder,'AC_PV_AC_IN_and_AC_OUT',560);
        exportGenerationPanels(ACPV15,localZone,cfg,["shed","fence"], ...
            outFolder,'AC_PV_Shed_and_Fence_reconstruction',900);
    end
    if cfg.writeThesisResults
        publishThesisResults(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder));
    end
    fprintf('Results saved to: %s\n',outFolder);
end
if cfg.makePlots || (writeFiles && cfg.savePlots)
    plotGenerationShares(Summary,cfg.makePlots,writeFiles && cfg.savePlots,outFolder);
end
fprintf('Simulation-ready AC-PV rows: %d / %d (empty if incomplete).\n',height(ACPV15_sim),height(ACPV15));

%% Local functions
function plotFroniusGaps(F,A,zone)
    % Each marker represents mean AC power over a five-minute slot. Keep NaNs
    % in the original curve so the line breaks where the archive has a gap.
    for k=find(A.Status=="Reconstructed")'
        a=A.StartUTC(k); b=A.EndUTC(k);
        window=F.Time>=a-hours(1) & F.Time<b+hours(1);
        t=F.Time(window)+minutes(2.5); t.TimeZone=zone;
        added=F.ReferenceReconstructed(window) & F.Time(window)>=a & F.Time(window)<b;
        original=12*F.pv_fronius_kWh(window);
        final=12*F.FinalEnergy_kWh(window);
        tag=a; tag.Format='yyyyMMdd_HHmm';
        figure('Name',['Fronius reconstruction ' char(tag) ' UTC'], ...
            'Color','w','Units','pixels','Position',[40 40 1600 900]);
        plot(t,original,'-o','MarkerSize',4,'DisplayName','Before synchronization');
        hold on;
        plot(t(added),final(added),'-s','MarkerSize',5,'LineWidth',1.6, ...
            'Color',[0.8 0.32 0.05],'DisplayName','Estimated from Huawei');
        a.TimeZone=zone; b.TimeZone=zone;
        xline(a,'--','Gap starts','HandleVisibility','off');
        xline(b,'--','Gap ends','HandleVisibility','off');
        xlabel(['Local time (' zone ')']); ylabel('Five-minute mean AC power [kW]');
        title(sprintf('Fronius gap reconstruction | %s | %d min | %.3f kWh estimated', ...
            char(string(dateshift(a,'start','day'),'dd MMM yyyy')),A.MissingMinutes(k),A.Estimated_kWh(k)));
        legend('Location','best'); grid on;
    end
end

function files=selectInputs(acFolder,vrmFolder,manual,useVRM)
    names={'Huawei_preprocessed.mat','Fronius_preprocessed.mat', ...
        'Hoymiles_preprocessed.mat','VRM_API_preprocessed.mat'};
    producers={'Huawei_preprocessing.m','Fronius_preprocessing.m', ...
        'Hoymiles_preprocessing.m','VRM_API_preprocessing.m'};
    folders={acFolder,acFolder,acFolder,vrmFolder};
    files={'','','',''};
    count=3+double(useVRM);
    for k=1:count
        expected=fullfile(folders{k},names{k});
        if ~manual && isfile(expected)
            files{k}=expected;
        else
            if ~usejava('desktop')
                error('Run %s to produce %s, or select the MAT file in desktop MATLAB.', ...
                    producers{k},expected);
            end
            if ~isfile(expected)
                fprintf('Expected output of %s: %s\n',producers{k},expected);
            end
            % If preprocessing has never run here, start at the nearest existing parent.
            initial=folders{k};
            while ~isfolder(initial)
                initial=fileparts(initial);
            end
            [name,folder]=uigetfile({'*.mat','MAT files'}, ...
                ['Select ' names{k}],fullfile(initial,names{k}));
            assert(~isequal(name,0),'Input selection cancelled.');
            files{k}=fullfile(folder,name);
        end
        fprintf('Input %s: %s\n',producers{k},files{k});
    end
    assert(numel(unique(files(1:count)))==count,'Select distinct stage outputs.');
end
function checkGrid(t,step)
    assert(isdatetime(t) && ~isempty(t) && strcmp(t.TimeZone,'UTC') && ...
        ~any(isnat(t)) && all(mod(posixtime(t),step)==0) && all(seconds(diff(t))==step), ...
        'Expected continuous UTC interval-start grid.');
end
function [y,idx]=alignValues(t,sourceT,x)
    [ok,idx]=ismember(t,sourceT); y=nan(size(t)); y(ok)=x(idx(ok));
end
function y=alignedCode(idx,x)
    y=zeros(size(idx)); ok=idx>0; y(ok)=double(x(idx(ok)));
end
function y=alignedFlag(idx,x)
    y=false(size(idx)); ok=idx>0; y(ok)=logical(x(idx(ok)));
end
function [T,A,delayAudit]=reconstructHoymiles(T,G,ht,hr,name,maxPower,cfg,vrm)
    G=G(string(G.Inverter)==name & G.RequiresReview,:); n=height(G);
    added=zeros(height(T),1); filled_s=added; frozen=false(height(T),1);
    fallbackAdded=added; fallbackSeconds=added;
    huaweiAdded=added; deltaAdded=added; powerAdded=added; delayAdjustedAdded=added;
    deltaSeconds=added; powerSeconds=added; huaweiSeconds=added;
    delayAudit=emptyDelayAudit();
    suspect=false(height(T),1); adjusted=suspect; change=added;
    ReferenceMethod=repmat("None",n,1); VRMReason=repmat("Not evaluated",n,1);
    VRMDeltaEnergy_kWh=nan(n,1); VRMPowerEnergy_kWh=nan(n,1);
    VRMPowerCoverage_pct=nan(n,1); VRMSharedL1_pct=nan(n,1); VRMReturnedBins=zeros(n,1);
    h=alignValues(T.Time,ht,hr); t=posixtime(T.Time); grid0=t(1);
    Status=repmat("Not processed",n,1); Allocated_kWh=zeros(n,1);
    Scale=nan(n,1); ReferenceEnergy_kWh=Scale; PeakReconstructed_kW=Scale;
    for k=1:n
        if ~cfg.reconstructGaps, Status(k)="Disabled by configuration"; continue; end
        a=posixtime(G.StartUTC(k)); b=posixtime(G.EndUTC(k)); E=G.Energy_kWh(k);
        if a<grid0 || b>t(end)+900 || b<=a, Status(k)="Outside source grid"; continue; end
        idx=(floor((a-grid0)/900)+1:ceil((b-grid0)/900))';
        ov=max(0,min(b,t(idx)+900)-max(a,t(idx)));
        idx=idx(ov>0); ov=ov(ov>0);
        assert(abs(sum(ov)-(b-a))<cfg.tol_s,'Gap overlap error.');
        assert(all(filled_s(idx)+ov<=T.GapSeconds(idx)+cfg.tol_s),'Gap ledger overlap.');
        if E<0 || ~isfinite(E), Status(k)="Invalid gap energy"; continue; end
        if E==0, Status(k)="Zero-energy suspect gap: review"; continue; end
        [w,method,info]=chooseVRM(vrm,idx,ov,E,maxPower,cfg);
        VRMReason(k)=info.reason; VRMDeltaEnergy_kWh(k)=info.delta;
        VRMPowerEnergy_kWh(k)=info.power; VRMPowerCoverage_pct(k)=100*info.coverage;
        VRMSharedL1_pct(k)=100*info.sharedL1; VRMReturnedBins(k)=info.returned;
        if method=="None"
            if any(~isfinite(h(idx))), Status(k)="Huawei reference unavailable/review"; continue; end
            w=h(idx).*ov/900; method="Huawei";
        end
        ReferenceEnergy_kWh(k)=sum(w);
        isFallback = sum(w)<=0;
        if isFallback
            if G.FrozenCounter(k) || string(G.Type(k))~="PositiveGap" || ...
                    E>cfg.maxFallbackEnergy_kWh+cfg.tol_kWh || ...
                    b-a>3600*cfg.maxFallbackGap_hours+cfg.tol_s
                Status(k)="Zero Huawei energy for positive target gap"; continue;
            end
            % Uniform allocation over the missing portion only, not the whole bin.
            e=E*ov/sum(ov);
        else
            Scale(k)=E/sum(w); e=w*Scale(k);
        end
        peak=max(e.*3600./ov);
        PeakReconstructed_kW(k)=peak;
        if peak>maxPower+1e-9, Status(k)="Exceeds configured power guard"; continue; end
        assert(abs(sum(e)-E)<cfg.tol_kWh,'Gap energy not conserved.');
        if ~isempty(info.delayAudit)
            events=info.delayAudit; events.Inverter(:)=name; events.GapID(:)=G.GapID(k);
            delayAudit=[delayAudit;events]; %#ok<AGROW>
            suspect(idx)=suspect(idx) | info.suspect;
            adjusted(idx)=adjusted(idx) | info.adjusted;
            change(idx)=change(idx)+info.change_kWh;
            repaired=idx(info.adjusted);
            delayAdjustedAdded(repaired)=delayAdjustedAdded(repaired)+e(info.adjusted);
        end
        added(idx)=added(idx)+e; filled_s(idx)=filled_s(idx)+ov;
        frozen(idx)=frozen(idx)|G.FrozenCounter(k);
        Allocated_kWh(k)=sum(e);
        if isFallback
            fallbackAdded(idx)=fallbackAdded(idx)+e;
            fallbackSeconds(idx)=fallbackSeconds(idx)+ov;
            Status(k)="Uniform low-energy fallback"; ReferenceMethod(k)="Uniform";
        else
            Status(k)="Reconstructed"; ReferenceMethod(k)=method;
            if method=="VRM delta"
                deltaSeconds(idx)=deltaSeconds(idx)+ov;
                deltaAdded(idx)=deltaAdded(idx)+e;
            elseif method=="VRM power"
                powerSeconds(idx)=powerSeconds(idx)+ov;
                powerAdded(idx)=powerAdded(idx)+e;
            else
                huaweiSeconds(idx)=huaweiSeconds(idx)+ov;
                huaweiAdded(idx)=huaweiAdded(idx)+e;
            end
        end
    end
    T.VRMDelaySuspect=suspect; T.VRMDelayAdjusted=adjusted; T.VRMDelayChange_kWh=change;
    assert(abs(sum(change))<cfg.tol_kWh,'Delayed-update adjustment changed inverter energy.');
    % Several gaps and methods can contribute to one quarter. Count only the
    % added energy from each accepted event, including its boundary portions.
    T.HuaweiAdded_kWh=huaweiAdded; T.VRMDeltaAdded_kWh=deltaAdded;
    T.VRMPowerAdded_kWh=powerAdded; T.DelayAdjustedAdded_kWh=delayAdjustedAdded;
    assert(all(abs(huaweiAdded+deltaAdded+powerAdded+fallbackAdded-added)<cfg.tol_kWh), ...
        'Per-method energy does not match the quarter-hour allocation.');
    T.ReferenceAddedEnergy_kWh=added-fallbackAdded;
    T.ReferenceFilledSeconds=filled_s-fallbackSeconds;
    T.ReferenceReconstructed=T.ReferenceFilledSeconds>cfg.tol_s;
    T.VRMDeltaReconstructed=deltaSeconds>cfg.tol_s;
    T.VRMPowerReconstructed=powerSeconds>cfg.tol_s;
    T.HuaweiReconstructed=huaweiSeconds>cfg.tol_s;
    T.FallbackAddedEnergy_kWh=fallbackAdded; T.FallbackFilledSeconds=fallbackSeconds;
    T.FallbackInterpolated=fallbackSeconds>cfg.tol_s;
    T.FinalComplete=abs(T.KnownSeconds+filled_s-900)<cfg.tol_s;
    T.FinalEnergy_kWh=T.KnownEnergy_kWh+added; T.FinalEnergy_kWh(~T.FinalComplete)=NaN;
    T.FinalQualityCode=T.QualityCode;
    T.FinalQualityCode(T.FinalComplete & T.ReferenceReconstructed)=4;
    T.FinalQualityCode(T.FinalComplete & T.ReferenceReconstructed & frozen)=5;
    % Code 8: uniform fallback. Codes 9/10: VRM delta/power allocation.
    % Reference and fallback flags remain independent for mixed quarters.
    T.FinalQualityCode(T.FinalComplete & T.FallbackInterpolated)=8;
    T.FinalQualityCode(T.FinalComplete & T.VRMDeltaReconstructed)=9;
    T.FinalQualityCode(T.FinalComplete & T.VRMPowerReconstructed)=10;
    T.FinalQualityCode(~T.FinalComplete)=0;
    assert(all(abs(T.FinalEnergy_kWh(T.Complete)-T.pv_hoymiles_kWh(T.Complete))<cfg.tol_kWh), ...
        'Original complete values changed.');
    assert(abs(sum(added)-sum(Allocated_kWh))<cfg.tol_kWh,'Allocation ledger mismatch.');
    A=G(:,{'Inverter','GapID','StartUTC','EndUTC','Duration_hours','Energy_kWh','FrozenCounter','Type'});
    A.ReferenceEnergy_kWh=ReferenceEnergy_kWh; A.Scale=Scale; A.Allocated_kWh=Allocated_kWh;
    A.PeakReconstructed_kW=PeakReconstructed_kW; A.Remaining_kWh=A.Energy_kWh-Allocated_kWh; A.Status=Status;
    A.FallbackInterpolated=Status=="Uniform low-energy fallback";
    A.ReferenceMethod=ReferenceMethod; A.VRMReason=VRMReason;
    A.VRMDeltaEnergy_kWh=VRMDeltaEnergy_kWh; A.VRMPowerEnergy_kWh=VRMPowerEnergy_kWh;
    A.VRMPowerCoverage_pct=VRMPowerCoverage_pct; A.VRMSharedL1_pct=VRMSharedL1_pct;
    A.VRMReturnedBins=VRMReturnedBins;
    assert(abs(sum(fallbackAdded)-sum(Allocated_kWh(A.FallbackInterpolated)))<cfg.tol_kWh, ...
        'Fallback allocation ledger mismatch.');
    fprintf('%s: allocated %.6f kWh; %.6f kWh pending; %d incomplete original-grid quarters.\n', ...
        char(name),sum(Allocated_kWh),sum(A.Remaining_kWh),nnz(~T.FinalComplete));
end
function [T,Q,A]=reconstructFronius(T,Q,ht,hr,cfg,zone)
    y=T.pv_fronius_kWh; original=y;
    hq=alignValues(Q.Time,ht,hr); h5=repelem(hq/3,3);
    [a,b]=runs(~isfinite(y)); n=numel(a);
    StartUTC=T.Time(a); EndUTC=T.Time(b)+minutes(5); MissingMinutes=5*(b-a+1);
    Estimated_kWh=nan(n,1); Scale=Estimated_kWh; FitQuarters=zeros(n,1);
    PeakReconstructed_kW=Estimated_kWh; Status=repmat("Not processed",n,1);
    reconstructed=false(height(T),1);
    for k=1:n
        if ~cfg.reconstructGaps, Status(k)="Disabled by configuration"; continue; end
        idx=(a(k):b(k))';
        if a(k)==1 || b(k)==height(T), Status(k)="Boundary: no extrapolation"; continue; end
        if any(T.OverlapReview(idx)|T.DSTReview(idx)), Status(k)="Overlap/DST review"; continue; end
        if MissingMinutes(k)>60*cfg.maxFroniusGap_hours, Status(k)="Long gap: review"; continue; end
        [scale,nfit]=fitFronius(Q,hq,StartUTC(k),EndUTC(k),cfg,zone);
        Scale(k)=scale; FitQuarters(k)=nfit;
        if ~isfinite(scale) || any(~isfinite(h5(idx))), Status(k)="Insufficient valid reference/fit"; continue; end
        est=scale*h5(idx); peak=max(est*12); PeakReconstructed_kW(k)=peak;
        if peak>cfg.maxFroniusPower_kW+1e-9, Status(k)="Exceeds configured power guard"; continue; end
        y(idx)=est; reconstructed(idx)=true; Estimated_kWh(k)=sum(est); Status(k)="Reconstructed";
    end
    assert(isequal(y(isfinite(original)),original(isfinite(original))),'Original Fronius energy changed.');
    T.FinalEnergy_kWh=y; T.ReferenceReconstructed=reconstructed;
    Q.FinalEnergy_kWh=sum(reshape(y,3,[]),1)'; Q.FinalComplete=isfinite(Q.FinalEnergy_kWh);
    Q.ReferenceReconstructed=any(reshape(reconstructed,3,[]),1)';
    A=table(StartUTC,EndUTC,MissingMinutes,Scale,FitQuarters,Estimated_kWh,PeakReconstructed_kW,Status);
end
function [scale,nfit]=fitFronius(Q,h,a,b,cfg,zone)
    % Pooled energy ratio from original direct quarters in nearby local clock
    % hours; exclude all quarters intersecting the real or artificial gap.
    t=Q.Time; mid=t+minutes(7.5); mid.TimeZone=zone;
    start=a; start.TimeZone=zone;
    centerHour=hour(start)+minute(start)/60+hours(b-a)/2;
    dist=abs(mod(hour(mid)+minute(mid)/60-centerHour+12,24)-12);
    window=min(12,hours(b-a)/2+cfg.froniusClockMargin_h);
    m=t>=a-days(cfg.froniusFitDays) & t<b+days(cfg.froniusFitDays) & ...
        (t+minutes(15)<=a | t>=b) & dist<=window & Q.Direct5minCount==3 & ...
        ~Q.DSTReview & ~Q.OverlapReview & ~Q.DurationReview & ~Q.PowerReview & Q.Complete & isfinite(h) & h>0 & ...
        isfinite(Q.pv_fronius_kWh);
    nfit=nnz(m); scale=NaN;
    if nfit>=cfg.minFitQuarters && sum(h(m))>=cfg.minFitEnergy_kWh
        scale=sum(Q.pv_fronius_kWh(m))/sum(h(m));
    end
end
function [a,b]=runs(m)
    d=diff([false;m(:);false]); a=find(d==1); b=find(d==-1)-1;
end
function V=emptyValidation()
    V=table(strings(0,1),zeros(0,1),NaT(0,1,'TimeZone','UTC'),NaT(0,1,'TimeZone','UTC'), ...
        zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
        'VariableNames',{'Inverter','Duration_hours','StartUTC','EndUTC','TrueEnergy_kWh','PredictedEnergy_kWh', ...
        'MAE_W','RMSE_W','PeakError_W','MaxCumulativeError_kWh','DailyEnergyMAE_kWh','InterpolatedFraction','Scale'});
    V.Bias_W=zeros(0,1); V.Correlation=zeros(0,1); V.EnergyError_kWh=zeros(0,1);
end
function V=validateHoymiles(T,ht,hr,name,period,cfg)
    V=emptyValidation(); h=alignValues(T.Time,ht,hr); y=T.pv_hoymiles_kWh;
    ok=T.Complete & ~T.FirstCounterBoundary & ~T.PreCommissioning & ~T.CounterCorrected & ...
        isfinite(y) & isfinite(h) & period;
    z=y; z(~ok)=0; hz=h; hz(~ok)=0;
    for dur=cfg.testDurations_h
        n=round(dur*4); if n>height(T), continue; end
        c=find(movsum(double(~ok),[0 n-1])==0 & movsum(z,[0 n-1])>=cfg.minTestEnergy_kWh & ...
            movsum(hz,[0 n-1])>0); c=c(c+n-1<=height(T));
        c=c(randperm(numel(c))); used=false(height(T),1); count=0;
        for a=c(:)'
            ix=(a:a+n-1)'; if any(used(ix)), continue; end
            actual=y(ix); r=h(ix); scale=sum(actual)/sum(r); p=r*scale;
            approx=mean(T.ShortPositiveGap(ix)|T.LowEnergyGap(ix));
            V=[V;metrics(name,T.Time(ix),actual,p,900,approx,scale)]; %#ok<AGROW>
            used(ix)=true; count=count+1; if count>=cfg.maxTestsPerDuration, break; end
        end
    end
end
function V=validateFronius(T,Q,ht,hr,cfg,zone)
    V=emptyValidation(); hq=alignValues(Q.Time,ht,hr); h5=repelem(hq/3,3);
    y=T.pv_fronius_kWh; ok=T.Quality==1 & ~T.DSTReview & ~T.OverlapReview & ~T.DurationReview & ~T.PowerReview & isfinite(h5) & isfinite(y);
    z=y; z(~ok)=0;
    % Real gap lengths, plus one/two hours. Exclude boundary lengths and long gaps.
    [a,b]=runs(~isfinite(y)); internal=a>1 & b<height(T); lengths=unique([12;24;b(internal)-a(internal)+1]); lengths=lengths(lengths<=cfg.maxFroniusGap_hours*12);
    for n=lengths(:)'
        if n>height(T), continue; end
        c=find(movsum(double(~ok),[0 n-1])==0 & movsum(z,[0 n-1])>=cfg.minTestEnergy_kWh);
        c=c(c+n-1<=height(T)); c=c(randperm(numel(c))); used=false(height(T),1); count=0;
        for a=c(:)'
            ix=(a:a+n-1)'; if any(used(ix)), continue; end
            [scale,~]=fitFronius(Q,hq,T.Time(ix(1)),T.Time(ix(end))+minutes(5),cfg,zone);
            if ~isfinite(scale), continue; end
            p=h5(ix)*scale;
            V=[V;metrics("Fronius",T.Time(ix),y(ix),p,300,0,scale)]; %#ok<AGROW>
            used(ix)=true; count=count+1; if count>=cfg.maxTestsPerDuration, break; end
        end
    end
end
function V=metrics(name,t,y,p,step,approx,scale)
    % Fronius validation is on 5-min slots (Huawei held constant inside quarter).
    % Hoymiles is evaluated at 15 min. Daily error uses UTC calendar days.
    err=p-y; eW=err*3600000/step; g=findgroups(dateshift(t,'start','day'));
    dayErr=splitapply(@sum,err,g);
    template=emptyValidation();
    V=table(name,numel(t)*step/3600,t(1),t(end)+seconds(step),sum(y),sum(p), ...
        mean(abs(eW)),sqrt(mean(eW.^2)),max(abs(eW)), ...
        max(abs(cumsum(err))),mean(abs(dayErr)),approx,scale, ...
        'VariableNames',template.Properties.VariableNames(1:13));
    V.Bias_W=mean(eW); V.Correlation=NaN;
    if numel(y)>1 && std(y)>0 && std(p)>0, r=corrcoef(y,p); V.Correlation=r(1,2); end
    V.EnergyError_kWh=sum(err);
end
function S=summarizeValidation(V)
    if isempty(V)
        S=table(strings(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
            'VariableNames',{'Inverter','Duration_hours','Tests','MAE_W','RMSE_W','MeanAbsEnergyError_kWh','MeanMaxCumulativeError_kWh'}); return;
    end
    [g,n,d]=findgroups(V.Inverter,V.Duration_hours);
    S=table(n,d,splitapply(@numel,V.MAE_W,g),splitapply(@mean,V.MAE_W,g), ...
        splitapply(@mean,V.RMSE_W,g),splitapply(@mean,abs(V.PredictedEnergy_kWh-V.TrueEnergy_kWh),g), ...
        splitapply(@mean,V.MaxCumulativeError_kWh,g), ...
        'VariableNames',{'Inverter','Duration_hours','Tests','MAE_W','RMSE_W','MeanAbsEnergyError_kWh','MeanMaxCumulativeError_kWh'});
    S.ValidationResolution_min=15*ones(height(S),1); S.ValidationResolution_min(S.Inverter=="Fronius")=5;
    S.Bias_W=splitapply(@mean,V.Bias_W,g);
    S.MeanWindowCorrelation=splitapply(@(v)mean(v,'omitnan'),V.Correlation,g);
    S.TotalEnergyError_kWh=splitapply(@sum,V.EnergyError_kWh,g);
    S.MeanInterpolatedFraction=splitapply(@mean,V.InterpolatedFraction,g);
    S.TotalTrueEnergy_kWh=splitapply(@sum,V.TrueEnergy_kWh,g);
    S.EnergyError_pct=100*S.TotalEnergyError_kWh./S.TotalTrueEnergy_kWh;
end
function T=periodReport(P,zone,period)
    t=P.Time; t.TimeZone=zone; [g,starts]=findgroups(dateshift(t,'start',period));
    if strcmp(period,'day'), stops=starts+caldays(1); else, stops=starts+calmonths(1); end
    expected=seconds(stops-starts)/900; available=splitapply(@numel,P.Complete,g);
    complete=splitapply(@nnz,P.Complete,g);
    % Sum AC-IN and AC-OUT on identical complete system support only.
    a=P.pv_ac_in_kWh; b=P.pv_ac_out_kWh; a(~P.Complete)=NaN; b(~P.Complete)=NaN;
    T=table(starts,expected,available,complete,100*complete./expected,complete==expected, ...
        splitapply(@sumKnown,a,g),splitapply(@sumKnown,b,g),splitapply(@sumKnown,a+b,g), ...
        splitapply(@nnz,P.Reconstructed,g),splitapply(@nnz,P.Review,g), ...
        'VariableNames',{'PeriodStartLocal','ExpectedBins','AvailableBins','CompleteBins','Coverage_pct', ...
        'FullPeriod','AC_IN_kWh','AC_OUT_kWh','AC_Total_kWh','ReconstructedBins','ReviewBins'});
    T.CompleteWithoutPreRecordingAssumptionBins=splitapply(@nnz,P.CompleteWithoutPreRecordingAssumption,g);
end
function v=sumKnown(x)
    if any(isfinite(x)), v=sum(x,'omitnan'); else, v=NaN; end
end
function T=utcText(T)
    for k=1:width(T)
        name=T.Properties.VariableNames{k}; x=T.(name);
        if isdatetime(x)
            if strcmp(name,'PeriodStartLocal'), x.Format='yyyy-MM-dd HH:mm:ss';
            else, x.TimeZone='UTC'; x.Format='yyyy-MM-dd''T''HH:mm:ss.SSS''Z'''; end
            T.(name)=string(x);
        end
    end
end

function R=vrmReference(A,t,inv,maxPower,cfg)
    % API15 candidates have explicit returned/provisional/invalid provenance.
    R=struct('delta',nan(size(t)),'q',zeros(size(t)), ...
        'power',nan(size(t)),'deltaOK',false(size(t)),'powerOK',false(size(t)), ...
        'maxPower',maxPower);
    R.time=t; R.inverter=inv; R.counter=nan(size(t));
    if ~cfg.useVRM, return; end
    f="vrm_pv_"+inv;
    if ismember(f+"_counter_kWh",string(A.Properties.VariableNames)) && ismember(inv,["shed","fence"])
        R.counter=alignValues(t,A.Time,A.(f+"_counter_kWh"));
    end
    vars=[f+"_kWh",f+"_QualityCode",f+"_W",f+"_PowerReview"];
    assert(all(ismember(vars,string(A.Properties.VariableNames))), ...
        'Unified VRM API15 missing fields for %s. Rerun unified preprocessing.',char(inv));
    [R.delta,ix]=alignValues(t,A.Time,A.(f+"_kWh"));
    R.q=alignedCode(ix,A.(f+"_QualityCode"));
    R.power=alignValues(t,A.Time,A.(f+"_W"))/4000;
    review=alignedFlag(ix,A.(f+"_PowerReview"));
    R.deltaOK=ismember(R.q,[1 2]) & isfinite(R.delta) & R.delta>=0 & ...
        R.delta*4<=maxPower+1e-9 & ~review;
    R.powerOK=isfinite(R.power)&R.power>=0&R.power*4<=maxPower+1e-9;
end

function [w,method,info]=chooseVRM(R,idx,ov,E,maxPower,cfg)
    % Work only on the overlap with missing time. The raw reference is NOT
    % added to the known local portions of the same bins.
    w=nan(size(ov)); method="None";
    info=struct('reason',"Disabled",'delta',NaN,'power',NaN, ...
        'coverage',NaN,'sharedL1',NaN,'returned',0);
    info.delayAudit=[];
    if ~cfg.useVRM, return; end
    frac=ov(:)/900;
    d=R.delta(idx).*frac; p=R.power(idx).*frac;
    dok=R.deltaOK(idx); pok=R.powerOK(idx);
    info.returned=nnz(R.q(idx)==1 & dok);
    info.coverage=sum(ov(pok))/sum(ov);
    % NaN in event totals means full-event support unavailable, NOT zero.
    if all(dok), info.delta=sum(d); end
    if all(pok), info.power=sum(p); end
    common=dok&pok;
    if any(common)
        % Disagreement on shared valid support, normalized by event energy.
        info.sharedL1=sum(abs(d(common)-p(common)))/max(E,cfg.tol_kWh);
    end
    if E<cfg.vrmMinGapEnergy_kWh
        info.reason="Below VRM minimum event energy"; return;
    end
    tol=max(cfg.vrmEnergyAbsTol_kWh,cfg.vrmEnergyRelTol*E);
    dMatch=all(dok) && info.returned>0 && info.delta>0 && abs(info.delta-E)<=tol;
    pMatch=all(pok) && info.power>0 && abs(info.power-E)<=tol;
    % Partial power availability is useful corroboration, but not a full-event
    % energy total. Require agreement where sufficient power coverage exists.
    enoughPower=info.coverage>=cfg.vrmMinPowerCoverage;
    consistent=~enoughPower || (isfinite(info.sharedL1) && info.sharedL1<=cfg.vrmPowerAgreementRelTol);
    if dMatch && consistent && max(E*d/sum(d).*3600./ov)<=maxPower+1e-9
        method="VRM delta";
        [w,info.delayAudit,info.suspect,info.adjusted]=checkDelayedDeltas(R,idx,ov,d,E/info.delta,cfg);
        info.change_kWh=(w-d)*(E/info.delta);
        if enoughPower, info.reason="Counter match; power corroborated";
        else, info.reason="Counter match; limited power corroboration"; end
    elseif pMatch && (~dMatch || consistent) && max(E*p/sum(p).*3600./ov)<=maxPower+1e-9
        w=p; method="VRM power"; info.reason="Complete power integral matches counter";
    else
        if dMatch && ~consistent, info.reason="Delta/power disagreement";
        elseif ~all(dok), info.reason="Delta coverage or power guard failed";
        else, info.reason="Event energy mismatch or power guard"; end
    end
end

function A=emptyDelayAudit()
    stamp=NaT(0,1,'TimeZone','UTC'); n=zeros(0,1); label=strings(0,1);
    A=table(label,n,stamp,stamp,stamp,n,n,n,n,n,n,label, ...
        'VariableNames',{'Inverter','GapID','StartUTC','SpikeUTC','EndUTCExclusive', ...
        'Quarters','WindowEnergy_kWh','VRMPowerAtSpike_W','OriginalSpike_W', ...
        'FinalSpike_W','FinalWindowPeak_W','Status'});
end

function [w,A,suspect,adjusted]=checkDelayedDeltas(R,idx,ov,d,scale,cfg)
    % d is the accepted, overlap-weighted VRM shape; scale maps it to the
    % measured local gap total. Never write into the original VRM series.
    w=d; A=emptyDelayAudit(); suspect=false(size(d)); adjusted=suspect;
    [first,last]=runs(R.q(idx)==2 & R.deltaOK(idx) & d==0);
    for j=1:numel(first)
        spike=last(j)+1;
        if spike>numel(idx) || spike-first(j)<cfg.delayMinZeroQuarters, continue; end
        k=idx(spike);
        if R.q(k)~=1 || ~R.powerOK(k) || R.delta(k)<cfg.delayMinDelta_kWh || ...
                R.delta(k)<cfg.delayPowerRatio*R.power(k), continue; end
        block=(first(j):spike)'; ix=idx(block); suspect(block)=true;
        total=sum(d(block)); originalW=scale*d(spike)*3600000/ov(spike);
        status="Flagged only (repair disabled)";
        if cfg.repairDelayedVRM
            [shape,status]=adjacentDayShape(R,ix,ov(block),total,cfg);
            if ~isempty(shape)
                proposed=total*shape;
                if any(scale*proposed*4>R.maxPower+1e-9)
                    status="Review: proposed power exceeds guard";
                else
                    assert(abs(sum(proposed)-total)*scale<cfg.tol_kWh,'Delay window energy mismatch.');
                    w(block)=proposed; adjusted(block)=true;
                end
            end
        end
        watts=scale*w(block).*3600000./ov(block);
        row=table(R.inverter,0,R.time(ix(1)),R.time(k),R.time(k)+minutes(15), ...
            numel(ix),scale*total,4000*R.power(k),originalW,watts(end),max(watts),status, ...
            'VariableNames',A.Properties.VariableNames);
        A=[A;row]; %#ok<AGROW>
    end
end

function [shape,status]=adjacentDayShape(R,ix,overlap,total,cfg)
    shape=[];
    status="Review: incomplete or unbounded counter plateau";
    if any(abs(overlap-900)>cfg.tol_s) || numel(ix)*0.25>cfg.delayMaxWindow_h || ix(1)<=1, return; end
    before=ix(1)-1;
    if R.q(before)~=1 || ~R.deltaOK(before) || R.delta(before)<=0, return; end
    counter=R.counter(ix(1:end-1)); recovery=R.counter(ix(end));
    if any(~isfinite(counter)) || max(counter)-min(counter)>cfg.tol_kWh || ...
            ~isfinite(recovery) || recovery<=counter(end)+cfg.tol_kWh, return; end

    % Same inverter on the immediately preceding and following days. Avoid
    % clock-change windows and crossing a known Fence configuration change.
    status="Review: adjacent days unavailable or configuration changed";
    neighbours=[ix-96,ix+96];
    if neighbours(1,1)<1 || neighbours(end,2)>numel(R.time), return; end
    bounds=R.time([neighbours(1,1) neighbours(end,2)]);
    bounds.TimeZone=cfg.startDate.TimeZone;
    if isdst(bounds(1))~=isdst(bounds(2)), return; end
    if R.inverter=="fence" && ~(bounds(2)+minutes(15)<=cfg.fenceSingleModuleEnd || ...
            bounds(1)>=cfg.fenceExpandedStart), return; end

    % A substantial, directly observed power profile during the apparent
    % plateau should be reviewed before replacing its timing with other days.
    plateau=ix(1:end-1);
    status="Review: power dropout not corroborated";
    if ~all(R.powerOK(plateau)) || sum(R.power(plateau))>cfg.vrmEnergyAbsTol_kWh, return; end

    % Both days must independently support the energy level and the daily
    % shape. Exclude provisional deltas, missing observations and hard faults.
    status="Review: adjacent-day energy or shape disagreement";
    if any(R.q(neighbours)~=1 | ~R.deltaOK(neighbours) | ~R.powerOK(neighbours),'all'), return; end
    power=R.power(neighbours); delta=R.delta(neighbours);
    powerTotals=sum(power,1); deltaTotals=sum(delta,1);
    if any(powerTotals<=0 | deltaTotals<=0) || ...
            any(abs(powerTotals-total)>cfg.delayDonorEnergyRelTol*total) || ...
            any(sum(abs(power-delta),1)>cfg.vrmPowerAgreementRelTol*deltaTotals), return; end
    dailyShapes=power./powerTotals;
    if sum(abs(dailyShapes(:,1)-dailyShapes(:,2)))>cfg.delayDonorShapeL1, return; end
    estimate=mean(dailyShapes,2);
    if estimate(end)>1/cfg.delayPowerRatio, return; end
    shape=estimate; status="Redistributed";
end

function [e,A]=preRecording(API,t,raw,inv,maxPower,cfg)
    e=nan(size(t)); first=raw.Time(1); initial=raw.CounterRaw_kWh(1);
    n=0; total=0; accepted=0; status="Disabled"; firstReturned=NaT(1,1,'TimeZone','UTC');
    if cfg.useVRM
        R=vrmReference(API,API.Time,inv,maxPower,cfg);
        earlier=API.Time+minutes(15)<=first;
        candidate=earlier & R.q==1 & R.deltaOK & R.delta>0;
        n=nnz(candidate); total=sum(R.delta(candidate));
        if n>0, firstReturned=API.Time(find(candidate,1)); end
        if cfg.recoverPreRecording
            if n==0, status="No earlier returned positive deltas";
            elseif ~isfinite(initial) || initial<0 || total>initial+cfg.vrmPreRecordingTol_kWh
                status="Rejected: exceeds initial counter or invalid initial value";
            elseif any(earlier & R.q==1 & ~R.deltaOK & isfinite(R.delta) & R.delta~=0)
                status="Rejected: implausible earlier returned delta";
            else
                x=nan(height(API),1); x(candidate)=R.delta(candidate);
                e=alignValues(t,API.Time,x); accepted=total;
                status="Earlier returned deltas recovered; remaining offset unknown";
            end
        end
    end
    A=table(inv,first,firstReturned,initial,n,total,accepted,sum(e,'omitnan'),initial-accepted,status, ...
        'VariableNames',{'Inverter','FirstLocalUTC','FirstEarlierReturnedUTC','InitialCounter_kWh', ...
        'ReturnedEarlierBins','CandidateEnergy_kWh','AcceptedFullSource_kWh','RecoveredInOutput_kWh', ...
        'UnexplainedInitialCounter_kWh','Status'});
end

function W=validateVRMWindows(V,S,Z,vs,vz,cfg)
    W=table(strings(0,1),zeros(0,1),NaT(0,1,'TimeZone','UTC'),NaT(0,1,'TimeZone','UTC'), ...
        strings(0,1),strings(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
        zeros(0,1),zeros(0,1), ...
        'VariableNames',{'Inverter','Duration_hours','StartUTC','EndUTC','Method','VRMReason', ...
        'HuaweiMAE_W','VRMMAE_W','HuaweiRMSE_W','VRMRMSE_W','HuaweiMaxCumulativeError_kWh','VRMMaxCumulativeError_kWh'});
    if ~cfg.useVRM, return; end
    for k=1:height(V)
        name=V.Inverter(k); if name=="Fronius", continue; end
        if name=="Shed", T=S; R=vs; else, T=Z; R=vz; end
        idx=find(T.Time>=V.StartUTC(k) & T.Time<V.EndUTC(k));
        if isempty(idx), continue; end
        y=T.pv_hoymiles_kWh(idx); E=sum(y); ov=900*ones(size(idx));
        [w,method,info]=chooseVRM(R,idx,ov,E,R.maxPower,cfg);
        mae=NaN; rmse=NaN; cum=NaN;
        if method~="None"
            err=E*w/sum(w)-y;
            mae=4000*mean(abs(err)); rmse=4000*sqrt(mean(err.^2)); cum=max(abs(cumsum(err)));
        end
        row=table(name,V.Duration_hours(k),V.StartUTC(k),V.EndUTC(k),method,info.reason, ...
            V.MAE_W(k),mae,V.RMSE_W(k),rmse,V.MaxCumulativeError_kWh(k),cum, ...
            'VariableNames',W.Properties.VariableNames);
        W=[W;row]; %#ok<AGROW>
    end
end

function A=summarizeVRMWindows(W)
    A=table(strings(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
        zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
        'VariableNames',{'Inverter','Duration_hours','Tests','Accepted','Accepted_pct', ...
        'DeltaAccepted','PowerAccepted','HuaweiMAE_Accepted_W','VRMMAE_Accepted_W', ...
        'HuaweiCumError_Accepted_kWh','VRMCumError_Accepted_kWh','HybridMAE_All_W'});
    if isempty(W), return; end
    [g,n,d]=findgroups(W.Inverter,W.Duration_hours);
    for i=1:numel(n)
        m=g==i; accepted=m & W.Method~="None";
        hy=W.HuaweiMAE_W(m); replace=W.Method(m)~="None";
        v=W.VRMMAE_W(m); hy(replace)=v(replace);
        row=table(n(i),d(i),nnz(m),nnz(accepted),100*nnz(accepted)/nnz(m), ...
            nnz(m & W.Method=="VRM delta"),nnz(m & W.Method=="VRM power"), ...
            mean(W.HuaweiMAE_W(accepted)),mean(W.VRMMAE_W(accepted)), ...
            mean(W.HuaweiMaxCumulativeError_kWh(accepted)),mean(W.VRMMaxCumulativeError_kWh(accepted)),mean(hy), ...
            'VariableNames',A.Properties.VariableNames);
        A=[A;row]; %#ok<AGROW>
    end
end

function plotGenerationShares(S,showFigure,saveFigure,outFolder)
    % Summary contains final interval energies over the configured output period.
    % Its known-energy sums represent a full period only when every bin is resolved.
    fig=figure('Name','AC-PV generation shares','Visible','off','Color','w', ...
        'Units','pixels','Position',[40 40 1120 600]);
    if ~showFigure, closeFigure=onCleanup(@() delete(fig)); end %#ok<NASGU>
    energy=S.KnownFinalEnergy_kWh;
    onACin=S.Inverter=="Huawei";
    total=sum(energy);
    if any(S.UnresolvedIntervals>0) || total<=0
        if any(S.UnresolvedIntervals>0)
            reason='Unresolved inverter intervals in the selected period.';
        else
            reason='No AC-coupled PV generation in the selected period.';
        end
        ax=axes('Parent',fig,'Visible','off');
        text(ax,0.5,0.5,{'Generation shares unavailable',reason}, ...
            'Units','normalized','HorizontalAlignment','center','FontSize',18);
    else
        % Huawei has the same blue slice on both panels. Each AC-OUT inverter
        % has a distinct colour. Both pies use the same total energy in kWh.
        layout=tiledlayout(fig,4,2,'TileSpacing','compact','Padding','compact');
        blue=[0 0.447 0.741]; orange=[0.850 0.325 0.098];
        drawSharePie(layout,1,'by connection point',["AC-IN";"AC-OUT"], ...
            [sum(energy(onACin));sum(energy(~onACin))]/total,[blue;orange]);
drawSharePie(layout,2,'By inverter',S.Inverter,energy/total, ...
    [0.12 0.55 0.43;   % Huawei  — teal
     0.55 0.39 0.68;   % Fronius — violet
     0.86 0.65 0.18;   % Shed    — ochre
     0.27 0.29 0.31]); % Fence   — charcoal
    end
    if showFigure, fig.Visible='on'; end
    if saveFigure
        drawnow;
        exportgraphics(fig,fullfile(outFolder,'AC_PV_Generation_Shares.png'),'Resolution',300);
    end
end

function drawSharePie(layout,column,heading,names,fractions,colours)
    ax=nexttile(layout,column,[3 1]);
    positive=fractions>0;
    % Use explicit legend values so even a small Fence slice remains readable.
    objects=pie(ax,100*fractions(positive),repmat({''},nnz(positive),1));
    keys=gobjects(numel(names),1);
    keys(positive)=objects(isgraphics(objects,'patch'));
    hold(ax,'on');
    for k=1:numel(names)
        if positive(k)
            keys(k).FaceColor=colours(k,:);
            keys(k).EdgeColor='white';
        else
            % A commissioned-later inverter can have a genuine 0% contribution.
            keys(k)=patch(ax,NaN,NaN,colours(k,:),'EdgeColor','white');
        end
    end
    title(ax,heading,'FontSize',20,'FontWeight','normal');
    labels=compose('%s  %.2f%%',names,100*fractions);
    key=legend(ax,keys,labels,'NumColumns',2,'FontSize',17,'Box','off');
    key.Layout.Tile=6+column; % Bottom row, directly below its own pie.
end

function exportGenerationPanels(T,zone,cfg,panels,folder,stem,heightPx)
    % Draw off-screen and release the figure even when a graphics export fails.
    fig=figure('Visible','off','Name',stem,'Color','w','Units','pixels','Position',[40 40 1600 heightPx]);
    closeFigure=onCleanup(@() delete(fig)); %#ok<NASGU>
    try
        drawGenerationPanels(fig,T,zone,cfg,panels,4,2);
        exportgraphics(fig,fullfile(folder,[stem '.png']),'Resolution',200);
    catch ME
        warning('Plot export failed (%s): %s',stem,ME.message);
    end
end

function drawGenerationPanels(fig,T,zone,cfg,panels,columns,fontScale)
    standaloneAC=isequal(panels,"AC");
    recoveryOnly=~any(panels=="AC");
    if recoveryOnly
        tiles=tiledlayout(fig,numel(panels),1,'TileSpacing','compact','Padding','compact');
    elseif ~standaloneAC
        tiles=tiledlayout(fig,numel(panels),columns,'TileSpacing','compact','Padding','compact');
    end
    % Fixed palette: a missing method on either inverter never shifts the other colours.
    labels=["Scaled Huawei profile","VRM interval energy","VRM power profile", ...
        "Constant-power allocation","Adjacent-day correction"];
    colours=[0.85 0.325 0.098; 0.83 0.61 0.08; 0.27 0.65 0.83; ...
        0.49 0.18 0.56; 0.00 0.46 0.32];
    used=false(1,numel(labels));
    legendAxis=gobjects(0);
    plotTime=T.Time; plotTime.TimeZone=zone;
    plotLimits=[plotTime(1),plotTime(end)+minutes(cfg.timeStep_min)];
    for row=1:numel(panels)
        if standaloneAC
            ax=axes('Parent',fig,'Units','pixels');
        elseif recoveryOnly
            ax=nexttile(tiles,row);
        else
            ax=nexttile(tiles,(row-1)*columns+1,[1 columns-1]);
        end
        if panels(row)=="AC"
            plot(ax,plotTime,T.pv_ac_in_W/1000); hold(ax,'on');
            acOut=plot(ax,plotTime,T.pv_ac_out_W/1000);
            if standaloneAC
                acOut.LineWidth=1.5*acOut.LineWidth;
            end
            ylabel(ax,'Power [kW]'); lgd=legend(ax,'AC-IN','AC-OUT');
            lgd.FontSize=9*fontScale;
            if ~standaloneAC, lgd.Layout.Tile=row*columns; end
        else
            [profile,visibleMethods]=plotRecovery(ax,T,panels(row),plotTime,colours);
            used=used | visibleMethods;
            if isempty(legendAxis)
                legendAxis=ax; legendProfile=profile; firstRecoveryRow=row;
            end
        end
        ax.FontSize=fontScale*ax.FontSize;
        grid(ax,'on'); xlim(ax,plotLimits);
        if plotLimits(2)==plotLimits(1)+calyears(1)
            xticks(ax,plotLimits(1):calmonths(3):plotLimits(2));
            xtickformat(ax,'MMM yyyy');
        end
        if recoveryOnly && row<numel(panels)
            ax.XTickLabel={};
        end
    end
    if ~standaloneAC
        xlabel(ax,'Local time');
    end
    if ~isempty(legendAxis)
        % All keys belong to one axis. Their NaN coordinates leave the curves
        % untouched; larger legend dots remain legible on a printed page.
        keys=legendProfile;
        for i=find(used)
            keys(end+1)=plot(legendAxis,plotTime(1),NaN,'.','Color',colours(i,:), ...
                'MarkerSize',5*get(groot,'defaultLineMarkerSize'),'DisplayName',char(labels(i))); %#ok<AGROW>
        end
        recoveryLegend=legend(legendAxis,keys,'AutoUpdate','off','FontSize',9*fontScale);
        if recoveryOnly
            recoveryLegend.Layout.Tile='east';
        else
            recoveryLegend.Layout.Tile=firstRecoveryRow*columns;
        end
    end
    if standaloneAC
        % Measure the actual legend after rendering at the export font size.
        validateattributes(cfg.acLegendGapPx,{'numeric'},{'scalar','real','finite','nonnegative'});
        ax.PositionConstraint='innerposition';
        lgd.Units='pixels';
        drawnow;
        key=lgd.Position;
        box=ax.InnerPosition;
        key(1)=fig.InnerPosition(3)-16-key(3); % 16 px beyond the legend frame
        box(3)=key(1)-cfg.acLegendGapPx-box(1);
        assert(box(3)>0,'acLegendGapPx leaves no room for the AC-IN/AC-OUT plot.');
        ax.InnerPosition=box;
        key(2)=box(2)+(box(4)-key(4))/2;
        lgd.Position=key;
    end
    drawnow; % Resolve the final layout before the off-screen export.
end

function [finalLine,used]=plotRecovery(ax,T,inv,plotTime,colours)
    if inv=="shed", suffix="Shed"; f="pv_hoymiles_shed_W"; else, suffix="Fence"; f="pv_hoymiles_fence_W"; end
    y=T.(f)/1000;
    finalLine=plot(ax,plotTime,y,'Color',[0 0.447 0.741],'DisplayName','Final profile');
    hold(ax,'on');
    delayed=T.("VRMDelayAdjusted"+suffix);
    % Retimed quarters already belong to VRM interval energy. Use the more
    % specific correction marker there so the same points are not plotted twice.
    masks=[T.("HuaweiReconstructed"+suffix),T.("VRMDeltaReconstructed"+suffix) & ~delayed, ...
        T.("VRMPowerReconstructed"+suffix),T.("FallbackInterpolated"+suffix),delayed] & isfinite(y);
    used=any(masks,1);
    for i=find(used)
        m=masks(:,i);
        plot(ax,plotTime(m),y(m),'.','Color',colours(i,:),'HandleVisibility','off');
    end
    ylabel(ax,char(suffix+" [kW]"));
end

function A=compareSources(API,t,orig,clean,cfg)
    A=table(strings(0,1),strings(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
        zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1),zeros(0,1), ...
        'VariableNames',{'Inverter','Reference','CommonBins','OriginalEnergy_kWh','VRMEnergy_kWh', ...
        'EnergyError_pct','MAE_W','RMSE_W','Bias_W','Correlation','ProvisionalZeroBins'});
    if ~cfg.useVRM, return; end
    names=["huawei","fronius","shed","fence"];
    caps=[16.5 cfg.maxFroniusPower_kW cfg.maxHoymilesPower_kW];
    for i=1:4
        R=vrmReference(API,t,names(i),caps(i),cfg);
        y=orig(:,i);
        for mode=1:3
            if mode==1, x=R.delta; ok=R.deltaOK & R.q==1; label="Returned delta only";
            elseif mode==2, x=R.delta; ok=R.deltaOK; label="Delta candidate";
            else, x=R.power; ok=R.powerOK; label="Average power"; end
            m=clean(:,i)&isfinite(y)&ok; n=nnz(m);
            ey=NaN; ex=NaN; ep=NaN; mae=NaN; rmse=NaN; bias=NaN; c=NaN;
            if n>0
                ey=sum(y(m)); ex=sum(x(m)); if ey>0, ep=100*(ex-ey)/ey; end
                err=4000*(x(m)-y(m)); mae=mean(abs(err)); rmse=sqrt(mean(err.^2)); bias=mean(err);
                if n>1 && std(y(m))>0 && std(x(m))>0, C=corrcoef(y(m),x(m)); c=C(1,2); end
            end
            row=table(names(i),label,n,ey,ex,ep,mae,rmse,bias,c,nnz(m & R.q==2 & mode==2), ...
                'VariableNames',A.Properties.VariableNames);
            A=[A;row]; %#ok<AGROW>
        end
    end
end

function A=compareTimeShifts(API,t,orig,eligible,cfg,zone)
    % Keep VRM at t. Moving a local timestamp forward by d minutes makes the
    % original local value at t-d comparable with the VRM value at t.
    A=table('Size',[0 6],'VariableTypes',{'string','string','double','double','double','logical'}, ...
        'VariableNames',{'Inverter','Period','Shift_min','PairedQuarters','MAE_Wh','IsMinimum'});
    if ~cfg.useVRM, return; end
    shifts=cfg.timeShiftMinutes(:);
    assert(isnumeric(shifts) && isreal(shifts) && all(isfinite(shifts)) && ...
        numel(shifts)>=2 && all(diff(shifts)>0) && all(mod(shifts,15)==0) && any(shifts==0), ...
        'timeShiftMinutes must contain increasing whole-quarter offsets including zero.');
    localTime=t; localTime.TimeZone=zone; localTime.Format='yyyy-MM';
    month=string(localTime);
    periods=["Overall";unique(month,'stable')];
    names=["Huawei","Fronius","Shed","Fence"];
    caps=[16.5 cfg.maxFroniusPower_kW cfg.maxHoymilesPower_kW];
    for i=1:numel(names)
        ref=vrmReference(API,t,lower(names(i)),caps(i),cfg);
        original=orig(:,i);
        original(~eligible(:,i))=NaN;
        shifted=nan(numel(t),numel(shifts));
        for j=1:numel(shifts)
            % Exact timestamp lookup. Values outside the study window stay NaN.
            shifted(:,j)=alignValues(t-minutes(shifts(j)),t,original);
        end
        % Use the same VRM timestamps at every offset for this inverter.
        % A positive returned device delta excludes assumed zeros and idle nights.
        common=ref.q==1 & ref.deltaOK & ref.delta>0 & all(isfinite(shifted),2);
        for p=1:numel(periods)
            keep=common;
            if periods(p)~="Overall", keep=keep & month==periods(p); end
            n=nnz(keep);
            mae=nan(size(shifts)); isMinimum=false(size(shifts));
            if n>0
                errorWh=1000*(shifted(keep,:)-ref.delta(keep));
                mae=mean(abs(errorWh),1)';
                isMinimum=abs(mae-min(mae))<=1e-10; % mark all numerical ties
            end
            k=numel(shifts);
            rows=table(repmat(names(i),k,1),repmat(periods(p),k,1),shifts, ...
                repmat(n,k,1),mae,isMinimum,'VariableNames',A.Properties.VariableNames);
            A=[A;rows]; %#ok<AGROW>
        end
    end
end

function plotTimeShiftAudit(A)
    overall=A(A.Period=="Overall",:);
    names=unique(overall.Inverter,'stable');
    figure('Name','AC_PV_TimeShift','Color','w','Units','pixels','Position',[40 40 1600 900]);
    tiles=tiledlayout(2,2,'TileSpacing','compact','Padding','compact');
    title(tiles,'Inverter timestamp alignment against VRM');
    xlabel(tiles,'Local timestamp offset [min] (positive = later)');
    ylabel(tiles,'Mean absolute difference [Wh per quarter-hour]');
    for label=[tiles.Title tiles.XLabel tiles.YLabel]
        label.FontSize=2*label.FontSize;
    end
    for i=1:numel(names)
        ax=nexttile(tiles);
        data=overall(overall.Inverter==names(i),:);
        plot(ax,data.Shift_min,data.MAE_Wh,'-o','LineWidth',1.8,'MarkerSize',5);
        % The tick labels, panel titles and subtitles share the axes font scale.
        ax.FontSize=2*ax.FontSize;
        hold(ax,'on'); grid(ax,'on');
        xline(ax,0,'--','Color',[0.35 0.35 0.35]);
        xticks(ax,data.Shift_min); xlim(ax,[data.Shift_min(1) data.Shift_min(end)]);
        if data.PairedQuarters(1)>0
            plot(ax,data.Shift_min(data.IsMinimum),data.MAE_Wh(data.IsMinimum),'d', ...
                'MarkerSize',9,'MarkerFaceColor',[0 0.45 0.32],'MarkerEdgeColor',[0 0.35 0.25]);
            title(ax,sprintf('%s (%d paired quarter-hours)',char(names(i)),data.PairedQuarters(1)));
            subtitle(ax,"Lowest difference at "+strjoin(string(data.Shift_min(data.IsMinimum)),", ")+" min");
        else
            title(ax,names(i));
            text(ax,0.5,0.5,{'No eligible quarter-hours','common to all offsets'}, ...
                'Units','normalized','HorizontalAlignment','center','FontSize',ax.FontSize);
        end
    end
end

function [T,G]=thesisReport(P,S,Z,F,months,coverage,shifts,gaps,ledger,api,nativeTimeUTC,firstFenceUTC,timestampPairs,cfg)
    % S and Z have already been sliced on the actual output grid. Additions
    % in the missing portion of a bin exclude its locally observed energy.
    columns={'HuaweiAdded_kWh','VRMDeltaAdded_kWh','VRMPowerAdded_kWh','FallbackAddedEnergy_kWh'};
    shed=sum(S{:,columns},1)'; fence=sum(Z{:,columns},1)';
    shed=[shed;sum(shed)]; fence=[fence;sum(fence)];
    assert(all(abs([shed(end);fence(end)]-ledger.AllocatedInOutputPeriod_kWh)<cfg.tol_kWh), ...
        'Study-period reconstruction table disagrees with the energy ledger.');
    methods=["Scaled Huawei profile";"VRM interval energies";"VRM power readings"; ...
        "Constant-power allocation";"Total"];
    allocated=shed+fence;
    hoymiles=sum(P.pv_hoymiles_shed_kWh+P.pv_hoymiles_fence_kWh);
    ac=sum(P.pv_ac_total_kWh);
    % An incomplete generation series has no whole-period total. Preserve NaN
    % in that denominator. A zero denominator also has no defined percentage.
    G=table(methods,shed,fence,allocated,pct(allocated,allocated(end)), ...
        pct(allocated,hoymiles),pct(allocated,ac),'VariableNames',{'Method', ...
        'Shed_kWh','Fence_kWh','Energy_kWh','ShareOfGap_pct','ShareOfHoymiles_pct','ShareOfAC_pct'});

    T=table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    codes=["Huawei","VRMDelta","VRMPower","Uniform","Total"];
    for i=1:height(G)
        prefix="Gap"+codes(i); note=G.Method(i);
        add(prefix+"KWh",G.Energy_kWh(i),"kWh",3,note);
        add(prefix+"ShedKWh",G.Shed_kWh(i),"kWh",3,note);
        add(prefix+"FenceKWh",G.Fence_kWh(i),"kWh",3,note);
        add(prefix+"ShareOfGap",G.ShareOfGap_pct(i),"percent",2,"Allocated Hoymiles gap energy");
        add(prefix+"ShareOfHoymiles",G.ShareOfHoymiles_pct(i),"percent",2,"Final Shed and Fence generation");
        add(prefix+"ShareOfAC",G.ShareOfAC_pct(i),"percent",2,"Final generation of all four AC inverters");
    end
    add("HoymilesKWh",hoymiles,"kWh",3,"Shed and Fence");
    add("ACInMWh",sum(P.pv_ac_in_kWh)/1000,"MWh",2,"Huawei");
    add("ACOutMWh",sum(P.pv_ac_out_kWh)/1000,"MWh",2,"Fronius and Hoymiles");
    add("ACTotalMWh",ac/1000,"MWh",2,"All AC-coupled PV");
    localBounds=[coverage.StartUTC;coverage.EndUTCExclusive];
    localBounds.TimeZone=cfg.startDate.TimeZone;
    localBounds.Format='yyyy-MM-dd HH:mm';
    add("PeriodStart",posixtime(localBounds(1)),"epoch seconds",0,string(localBounds(1)));
    add("PeriodEndExclusive",posixtime(localBounds(2)),"epoch seconds",0,string(localBounds(2)));
    % Format dates from the actual output grid in both manual and auto modes.
    % Subtract one interval before finding the last included local calendar day.
    edges=[localBounds(1);dateshift(localBounds(2)-minutes(cfg.timeStep_min),'start','day')];
    prefixes=["StudyStart";"StudyLastDay"];
    styles=["Long","Short","ISO","Numeric"];
    formats=["d MMMM yyyy","d MMM yyyy","yyyy-MM-dd","dd.MM.yyyy"];
    for i=1:numel(edges)
        for j=1:numel(styles)
            addDate(prefixes(i)+styles(j),edges(i),formats(j));
        end
    end
    utcFormat="yyyy-MM-dd'T'HH:mm:ss'Z'";
    addDate("StudyStartLocal",localBounds(1),"yyyy-MM-dd HH:mm XXX");
    addDate("StudyEndExclusiveLocal",localBounds(2),"yyyy-MM-dd HH:mm XXX");
    addDate("StudyStartUTC",coverage.StartUTC,utcFormat);
    addDate("StudyEndExclusiveUTC",coverage.EndUTCExclusive,utcFormat);
    % Every expected quarter belongs to exactly one quality class per channel.
    % Where an imported archive does not reach the study boundary, use Unknown.
    % Disabled VRM or a missing quality column has no reportable classification.
    channelNames=["Controller","Charge","Discharge"];
    fields=["MPPTYieldQualityCode","BatteryChargeQualityCode","BatteryDischargeQualityCode"];
    classes=["Unknown","Returned","Provisional","Invalid"];
    [found,idx]=ismember(P.Time,api.Time);
    for channel=1:numel(fields)
        counts=nan(1,4);
        if cfg.useVRM && ismember(fields(channel),string(api.Properties.VariableNames))
            q=zeros(height(P),1);
            qualityCode=api.(fields(channel));
            q(found)=double(qualityCode(idx(found)));
            assert(all(ismember(q,0:3)),'Unexpected VRM quality code in %s.',fields(channel));
            counts=sum(q==(0:3),1);
            assert(sum(counts)==coverage.ExpectedBins,'Incomplete VRM classification on the study grid.');
        end
        for k=1:numel(classes)
            add("VRMCore"+channelNames(channel)+classes(k),counts(k),"quarters",0,fields(channel));
        end
    end
    % Study bounds are local calendar boundaries, so a reading just after local
    % midnight on 1 October belongs to October even if its UTC date is in September.
    nativeLocal=nativeTimeUTC;
    nativeLocal.TimeZone=localBounds.TimeZone;
    inStudy=nativeLocal>=localBounds(1) & nativeLocal<localBounds(2);
    monthSets={nativeLocal(inStudy),nativeLocal(nativeLocal>=localBounds(2))};
    keys=["VRMNativeStudyMonths","VRMNativeAfterMonths"];
    for k=1:numel(keys)
        nMonths=NaN; description="n/a";
        if ~isempty(nativeLocal)
            monthsObserved=unique(dateshift(monthSets{k},'start','month'));
            nMonths=numel(monthsObserved);
            description=monthRanges(monthsObserved);
        end
        add(keys(k),nMonths,"months",0,description);
    end
    % Compare the original Fence installation from the first full local day
    % after logging began. Respect both the master study dates and the known
    % single-module period if the study is subsequently extended.
    firstFenceLocal=firstFenceUTC;
    firstFenceLocal.TimeZone=localBounds.TimeZone;
    firstFullDay=dateshift(firstFenceLocal,'start','day')+caldays(1);
    shareStart=max(localBounds(1),firstFullDay);
    shareEnd=min(localBounds(2),cfg.fenceSingleModuleEnd);
    expected=max(0,minutes(shareEnd-shareStart)/cfg.timeStep_min);
    if expected>0
        addDate("FenceShareStartLong",shareStart,"d MMMM yyyy");
        addDate("FenceShareLastDayLong",shareEnd-minutes(cfg.timeStep_min),"d MMMM yyyy");
    else
        add("FenceShareStartLong",NaN,"epoch seconds",0,"n/a");
        add("FenceShareLastDayLong",NaN,"epoch seconds",0,"n/a");
    end
    [paired,fenceEnergy,totalPV]=fenceVRMShare(api,shareStart,shareEnd);
    add("FenceShareExpectedQuarters",expected,"quarters",0,"Study and single-module period overlap");
    add("FenceShareValidQuarters",paired,"quarters",0,"All five PV channel energies passed VRM preprocessing checks");
    add("FenceShareEnergyKWh",fenceEnergy,"kWh",2,"Fence on common valid quarters");
    add("FenceShareTotalPVKWh",totalPV,"kWh",2,"Charge controller plus all four AC inverters on common valid quarters");
    add("FenceSharePercent",pct(fenceEnergy,totalPV),"percent",2,"Fence share of total recorded PV yield");
    add("IntervalMinutes",cfg.timeStep_min,"min",0,"Duration of one output interval");
    add("ExpectedQuarters",coverage.ExpectedBins,"quarters",0,"Selected output period");
    add("CompleteQuarters",coverage.CompleteBins,"quarters",0,"All four final values available");
    add("Coverage",coverage.Complete_pct,"percent",2,"All four final values available");
    add("ReconstructedQuarters",coverage.ReconstructedBins,"quarters",0,"At least one inverter flagged");
    add("ReconstructedQuarterShare",100*coverage.ReconstructedBins/coverage.ExpectedBins, ...
        "percent",1,"All quarter-hours in selected period");
    early=sum(P.pv_hoymiles_shed_kWh(P.PreRecordingRecoveredShed))+ ...
        sum(P.pv_hoymiles_fence_kWh(P.PreRecordingRecoveredFence));
    add("PreRecordingKWh",early,"kWh",3,"Earlier VRM readings outside local counter gaps");
    add("RetimedKWh",sum(S.DelayAdjustedAdded_kWh)+sum(Z.DelayAdjustedAdded_kWh), ...
        "kWh",3,"Energy in adjusted windows already included in VRM interval energies");
    add("RetimedQuarters",nnz(P.VRMDelayAdjustedShed | P.VRMDelayAdjustedFence), ...
        "quarters",0,"Distinct quarters with adjusted timing");
    use=F.ReferenceReconstructed & F.Time>=coverage.StartUTC & F.Time<coverage.EndUTCExclusive;
    add("FroniusReconstructedKWh",sum(F.FinalEnergy_kWh(use)),"kWh",3,"Only five-minute energy added during synchronization");
    add("FroniusReconstructedSlots",nnz(use),"intervals",0,"Five-minute slots reconstructed in the study period");
    huaweiComplete=nnz(isfinite(P.HuaweiOriginal_kWh));
    add("HuaweiCompleteQuarters",huaweiComplete,"quarters",0,"Available in Huawei15 on the selected study grid");
    add("HuaweiMissingQuarters",height(P)-huaweiComplete,"quarters",0,"Includes quarters outside Huawei archive coverage");
    complete=nnz(isfinite(P.FroniusOriginal_kWh));
    add("FroniusCompleteQuarters",complete,"quarters",0,"Available in Fronius15 before synchronization");
    add("FroniusMissingQuarters",height(P)-complete,"quarters",0,"Includes quarters outside archive coverage");
    [a,b]=runs(~isfinite(F.pv_fronius_kWh));
    overlaps=F.Time(a)<coverage.EndUTCExclusive & F.Time(b)+minutes(5)>coverage.StartUTC;
    add("FroniusGapCount",nnz(overlaps),"gaps",0,"Original contiguous archive gaps intersecting the study period");

    % This test compares the two five-minute archive label conventions. It
    % uses the raw matched pairs from preprocessing, separately from the
    % quarter-hour offset sweep in TimeShiftAudit. Each paired quarter counts once.
    nPairs=NaN; startMAE=NaN; endMAE=NaN;
    if width(timestampPairs)>0
        inside=timestampPairs.Time>=coverage.StartUTC & timestampPairs.Time<coverage.EndUTCExclusive;
        nPairs=nnz(inside);
        if nPairs>0
            startMAE=mean(timestampPairs.StartAbsError_Wh(inside));
            endMAE=mean(timestampPairs.EndAbsError_Wh(inside));
        end
    end
    add("FroniusLabelPairs",nPairs,"quarters",0,"Matched quarters for both timestamp conventions");
    add("FroniusStartMAEWh",startMAE,"Wh",2,"Mean absolute difference with start labels");
    add("FroniusEndMAEWh",endMAE,"Wh",2,"Mean absolute difference with end labels");
    relation="n/a";
    if isfinite(endMAE)
        if endMAE<startMAE, relation="lower than";
        elseif endMAE>startMAE, relation="higher than";
        else, relation="equal to";
        end
    end
    add("FroniusEndMinusStartWh",endMAE-startMAE,"Wh",2,relation);

    % The monthly extremes use complete local calendar months only. Context
    % contains the winning month; on a tie it contains the first such month.
    full=months(months.FullPeriod,:);
    add("CompleteMonths",height(full),"months",0,"Complete local calendar months");
    add("MinMonthlyCoverage",min(months.Coverage_pct),"percent",2,"Lowest coverage of a local calendar month");
    add("MonthsInPeriod",height(months),"months",0,"Local calendar months intersecting the output");
    lo=NaN; hi=NaN; lowMonth=""; highMonth="";
    if ~isempty(full)
        [lo,j]=min(full.AC_Total_kWh); [hi,k]=max(full.AC_Total_kWh);
        monthNames=full.PeriodStartLocal; monthNames.Format='yyyy-MM';
        lowMonth=string(monthNames(j)); highMonth=string(monthNames(k));
    end
    add("MinMonthMWh",lo/1000,"MWh",2,lowMonth);
    add("MaxMonthMWh",hi/1000,"MWh",2,highMonth);
    for inverter=["Huawei","Fronius","Shed","Fence"]
        a=shifts(shifts.Period=="Overall" & shifts.Inverter==inverter,:);
        zero=a(a.Shift_min==0,:);
        n=NaN; mae=NaN; best=NaN; minima="";
        if ~isempty(zero)
            n=zero.PairedQuarters; mae=zero.MAE_Wh;
            winners=a.Shift_min(a.IsMinimum);
            if ~isempty(winners), minima=strjoin(string(winners)," / "); end
            if isscalar(winners), best=winners; end
        end
        add(inverter+"ShiftPairs",n,"quarters",0,"Identical support at every tested offset");
        add(inverter+"ZeroShiftMAE",mae,"Wh",2,"Mean absolute difference at zero offset");
        add(inverter+"BestShift",best,"min",0,minima); % no unique winner on a tie
    end
    % Report the largest unfiltered Shed interval as the data-quality example.
    % Earlier upstream MAT files may contain the cleaned series only.
    peak=NaN; reported=NaN; at="";
    if cfg.useVRM && ismember('vrm_pv_shed_raw_kWh',api.Properties.VariableNames)
        raw=api.vrm_pv_shed_raw_kWh;
        ix=find(api.Time>=coverage.StartUTC & api.Time<coverage.EndUTCExclusive & isfinite(raw));
        if ~isempty(ix)
            [peak,j]=max(raw(ix)); k=ix(j);
            reported=api.vrm_pv_shed_W(k)/1000;
            t=api.Time(k); t.Format='yyyy-MM-dd HH:mm'; at=string(t)+" UTC";
        end
    end
    add("ShedLargestRawVRMKWh",peak,"kWh",3,at);
    add("ShedLargestRawVRMImpliedKW",4*peak,"kW",0,at);
    add("ShedLargestRawVRMReportedKW",reported,"kW",2,at);
    % Full counter increases for cited examples, explicitly distinguished from
    % period-clipped method totals. Use device and UTC start rather than row ID.
    events=gaps(gaps.StartUTC<coverage.EndUTCExclusive & gaps.EndUTC>coverage.StartUTC,:);
    for i=1:height(events)
        stamp=events.StartUTC(i); stamp.Format='yyyyMMdd''T''HHmmssSSS';
        key=string(events.Inverter(i))+"Gap"+string(stamp)+"KWh";
        add(key,events.Energy_kWh(i),"kWh",3,"Full counter increase / "+events.ReferenceMethod(i));
    end
    add("VRMEnabled",double(cfg.useVRM),"flag",0,"VRM reference enabled");
    add("ReconstructionEnabled",double(cfg.reconstructGaps),"flag",0,"Gap reconstruction enabled");
    add("DelayRepairEnabled",double(cfg.repairDelayedVRM),"flag",0,"Delayed VRM update repair enabled");
    add("VRMMinGapWh",1000*cfg.vrmMinGapEnergy_kWh,"Wh",1,"Minimum gap energy for VRM");
    add("VRMAbsToleranceWh",1000*cfg.vrmEnergyAbsTol_kWh,"Wh",1,"Absolute VRM match tolerance");
    add("VRMRelTolerance",100*cfg.vrmEnergyRelTol,"percent",2,"Relative VRM match tolerance");
    add("FallbackMaxWh",1000*cfg.maxFallbackEnergy_kWh,"Wh",1,"Maximum constant-power gap energy");
    add("FallbackMaxHours",cfg.maxFallbackGap_hours,"h",1,"Maximum constant-power gap duration");
    add("ShiftMinMinutes",min(cfg.timeShiftMinutes),"min",0,"Configured timing diagnostic");
    add("ShiftMaxMinutes",max(cfg.timeShiftMinutes),"min",0,"Configured timing diagnostic");
    add("ShiftOffsetCount",numel(cfg.timeShiftMinutes),"offsets",0,"Configured timing diagnostic");
    assert(numel(unique(T.Key))==height(T),'Thesis metric keys must be unique within a stage.');
    stamps=[coverage.StartUTC;coverage.EndUTCExclusive;datetime('now','TimeZone','UTC')];
    stamps.Format='yyyy-MM-dd''T''HH:mm:ss''Z''';
    T.PeriodStartUTC=repmat(string(stamps(1)),height(T),1);
    T.PeriodEndUTCExclusive=repmat(string(stamps(2)),height(T),1);
    T.GeneratedUTC=repmat(string(stamps(3)),height(T),1);

    function addDate(key,t,format)
        add(key,posixtime(t),"epoch seconds",0,string(t,format,"en_US"));
    end

    function add(key,value,unit,places,context)
        % Value retains numerical precision. Display uses the thesis precision
        % and distinguishes a small positive percentage from a true zero.
        displayText="NA";
        if isfinite(value)
            displayText=string(sprintf('%.*f',places,value));
            if unit=="percent" && value>0 && value<10^(-places)
                displayText="<"+string(sprintf('%.*f',places,10^(-places)));
            end
        end
        T(end+1,:)={key,value,unit,displayText,context};
    end
end

function description=monthRanges(months)
    % Keep interruptions visible if an acquisition skips a calendar month.
    if isempty(months), description="none"; return; end
    split=find(months(2:end)~=months(1:end-1)+calmonths(1));
    first=[1;split(:)+1]; last=[split(:);numel(months)];
    parts=strings(size(first));
    for k=1:numel(first)
        a=months(first(k)); b=months(last(k));
        parts(k)=string(b,"MMMM yyyy","en_US");
        if a~=b
            firstFormat="MMMM";
            if year(a)~=year(b), firstFormat="MMMM yyyy"; end
            parts(k)=string(a,firstFormat,"en_US")+" through "+parts(k);
        end
    end
    description=strjoin(parts," / ");
end

function [paired,fenceEnergy,totalPV]=fenceVRMShare(api,first,last)
    % Use VRM quarter-hour energies for both numerator and denominator.
    % Count each PV source once. Codes 1 and 2 mean returned and provisional
    % zero respectively. Exclude an interval from both sums if any channel
    % fails the published preprocessing checks.
    paired=NaN; fenceEnergy=NaN; totalPV=NaN;
    if last<=first, paired=0; return; end
    prefix="vrm_pv_"+["huawei","fronius","shed","fence"];
    required=["mppt_yield_kWh","MPPTYieldQualityCode",prefix+"_kWh",prefix+"_QualityCode",prefix+"_PowerReview"];
    if ~all(ismember(required,string(api.Properties.VariableNames))), return; end
    window=api.Time>=first & api.Time<last;
    energyFields=["mppt_yield_kWh",prefix+"_kWh"];
    energy=api{window,energyFields};
    quality=api{window,["MPPTYieldQualityCode",prefix+"_QualityCode"]};
    powerReview=api{window,prefix+"_PowerReview"};
    ok=all(isfinite(energy) & energy>=0 & ismember(quality,[1 2]),2) & all(powerReview==0,2);
    paired=nnz(ok);
    if paired>0
        fenceEnergy=sum(energy(ok,energyFields=="vrm_pv_fence_kWh"));
        totalPV=sum(sum(energy(ok,:),1));
    end
end

function y=pct(x,total)
    y=nan(size(x));
    if isfinite(total) && total>0, y=100*x/total; end
end

function publishThesisResults(metrics,folder)
    % One file per producing script: concurrent stages never merge or
    % overwrite each other's rows. Stage the complete CSV before replacing it.
    if ~isfolder(folder), mkdir(folder); end
    destination=fullfile(folder,'AC_PV_synchronization.csv');
    temporary=[tempname(folder) '.csv'];
    cleanup=onCleanup(@() removeTemporaryFile(temporary)); %#ok<NASGU>
    writetable(metrics,temporary,'Encoding','UTF-8','QuoteStrings',false);
    [ok,message]=movefile(temporary,destination,'f');
    assert(ok,'Could not publish thesis results to %s: %s',destination,message);
    fprintf('Thesis results (%d metrics): %s\n',height(metrics),destination);
end

function removeTemporaryFile(path)
    if isfile(path), delete(path); end
end
