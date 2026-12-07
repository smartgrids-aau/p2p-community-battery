%% Reconstruction of household electricity demand
% Purpose      Reconstruct the producer household's AC demand for each study
%              quarter-hour from grid, PV, MultiPlus and VRM measurements.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place in Load_Reconstruction and run the complete script after
%              VRM_API_preprocessing.m, Grid_Meter_preprocessing.m,
%              MultiPlus_model_identification.m and DC_PV_reconstruction.m.
%              Section 1 controls the project folder, fallbacks and exports.
%              Run section 9 alone to export the thesis demand figure from
%              an existing load_results/Load_reconstructed.mat.
% Input        VRM_API_preprocessed.mat supplies API15 and native measurements.
%              Grid_Meter_preprocessed.mat supplies import and export in Grid15.
%              DC_PV_corrected.mat supplies the study grid and PV energy in DC15.
%              MultiPlus_model.m uses SelectedModel from MultiPlus_model_parameters.mat.
% Output       load_results/Load_reconstructed.mat contains Load15 and the complete
%              simulation input Load15_sim. SourceSummary lists the selected routes.
%              Load_monthly_demand.png shows monthly household demand for the thesis.
%              Load_monthly.png also shows coverage. Load_comparison_week.png
%              compares balance-derived demand with native VRM consumption.
%              thesis_results/Load_reconstruction.csv supplies the Chapter 4
%              values (LaTeX dataset name Load).
% Conventions  Quarter-hours start in UTC. Power is the interval mean in W and
%              energy is in kWh. Grid import, battery charging and MultiPlus AC
%              absorption are positive. Calendar figures use Austrian local time.
% Quality      Keep signed candidate balances, source codes, unresolved values
%              and review flags. Compare selected balance estimates against
%              complete native consumption on the same study quarter-hours.
% API manual   https://vrm-api-docs.victronenergy.com/
% AI support   AI tools assisted with restructuring, documenting source selection,
%              checking the energy balance and implementing the thesis exports.
clearvars; clc; close all;

%% 1. Configure the reconstruction and locate the V6 inputs
cfg.selectProjectFolder = false;    % true opens a picker for the V6 root
cfg.nativeStep_s = [];              % inherit the MultiPlus integration limits; set [min max] to override
cfg.disagreementThreshold_W = 250; % diagnostic, not sensor accuracy
cfg.loadReviewPower_W = 45000;     % review only, not a physical limit
cfg.allowProvisionalCounters = true; % always flagged when selected
cfg.allowAllocationFallback = true;  % last resort; not independent metering
cfg.allowProvisionalAllocation = true;
cfg.allowSmallNegativeCorrection = false; % opt-in; retain raw residual
cfg.smallNegativeTolerance_W = 80; % 20 Wh per quarter, review assumption
cfg.makePlots = true;
cfg.savePlots = true;
cfg.writeCSV = true;
cfg.writeThesisResults = true;       % independent of detailed CSVs and figures
cfg.thesisResultsFolder = 'thesis_results';
scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script in Load_Reconstruction first.');
project = fileparts(scriptFolder);
if cfg.selectProjectFolder
    project = uigetdir(project,'Select the V6 project folder containing VRM_Preprocessing');
    if isequal(project,0), fprintf('Load reconstruction cancelled.\n'); return; end
end
vrmFile = fullfile(project,'VRM_Preprocessing','api_results','VRM_API_preprocessed.mat');
gridFile = fullfile(project,'Grid_Meter_Preprocessing','grid_meter_results','Grid_Meter_preprocessed.mat');
dcFile = fullfile(project,'DC_PV_Reconstruction','dc_pv_results','DC_PV_corrected.mat');
mpDir = fullfile(project,'MultiPlus_Modelling');
mpFile = fullfile(mpDir,'multiplus_results','MultiPlus_model_parameters.mat');
out = fullfile(project,'Load_Reconstruction','load_results');
required = {vrmFile,gridFile,dcFile,mpFile,fullfile(mpDir,'MultiPlus_model.m')};
for j = 1:numel(required)
    assert(isfile(required{j}),'Missing V6 stage file: %s',required{j});
end
addpath(mpDir);
V = load(vrmFile,'API15','measurements','Metadata');
G = load(gridFile,'Grid15');
D = load(dcFile,'DC15','Metadata');
B = load(mpFile,'SelectedModel','cfg','Metadata');
assert(isfield(V,'API15') && isfield(G,'Grid15') && isfield(D,'DC15'), ...
    'Expected the V6 VRM, grid-meter and DC-PV stage tables.');
assert(all(isfield(B,{'SelectedModel','cfg'})) && all(isfield(B.cfg,{'validationStart','testStart'})), ...
    'Run MultiPlus_model_identification.m to generate model parameters and split dates.');
vrmRunID = checkRunIDs(V,D,B);
cfg.localZone = 'Europe/Vienna';
if isfield(D,'Metadata') && isfield(D.Metadata,'LocalZone'), cfg.localZone = D.Metadata.LocalZone; end
if isempty(cfg.nativeStep_s)
    cfg.nativeStep_s = [50 70]; % original limits for older parameter files
    if isfield(B.cfg,'validStep_s'), cfg.nativeStep_s = B.cfg.validStep_s; end
end
validateattributes(cfg.nativeStep_s,{'numeric'},{'vector','numel',2,'positive','finite','<=',900});
assert(cfg.nativeStep_s(1)<=cfg.nativeStep_s(2),'Invalid native integration step limits.');
assert(B.cfg.validationStart<B.cfg.testStart,'Invalid chronological boundaries in the MultiPlus parameters.');
A = V.API15; Grid15 = G.Grid15; PV = D.DC15;
if isfield(V,'measurements') && ~isempty(V.measurements)
    M = V.measurements;
else
    M = table(NaT(0,1,'TimeZone','UTC'),zeros(0,1),zeros(0,1), ...
        'VariableNames',{'Time','load_W','multi_ac_W'});
    warning('No native VRM readings in %s. Native routes and comparisons have no support.',vrmFile);
end
clear V G D
requireFields(A,{'Time','vrm_load_W','vrm_grid_W','vrm_pv_ac_in_W', ...
    'vrm_pv_ac_out_W','multi_ac_W','bat_dc_W','bat_charge_kWh', ...
    'bat_discharge_kWh','BatteryChargeQualityCode', ...
    'BatteryDischargeQualityCode','vrm_load_allocation_kWh', ...
    'alloc_Pc_QualityCode','alloc_Gc_QualityCode','alloc_Bc_QualityCode'},'API15');
requireFields(M,{'Time','load_W','multi_ac_W'},'measurements');
requireFields(Grid15,{'Time','grid_import_kWh','grid_export_kWh','Complete'},'Grid15');
requireFields(PV,{'Time','pv_ac_in_kWh','pv_ac_out_kWh','pv_ac_total_kWh', ...
    'pv_dc_corrected_kWh','PVComplete','Review'},'DC15');
A.Time = utc(A.Time); M.Time = utc(M.Time);
Grid15.Time = utc(Grid15.Time); PV.Time = utc(PV.Time);
checkGrid(A.Time,false); checkGrid(Grid15.Time,false); checkGrid(PV.Time,true);
assert(all(seconds(diff(M.Time))>0),'Native timestamps must increase strictly.');

%% 2. Align inputs on the complete study grid from AC-PV synchronization
% Missing external-meter readings disable routes that require the meter.
% Direct VRM demand can still be available in the same interval.
Load15 = PV;
Time = Load15.Time;
n = height(Load15);
[hg,ig] = ismember(Time,Grid15.Time);
[ha,ia] = ismember(Time,A.Time);
Load15.PVReview = logical(Load15.Review);
Load15.GridMeterAvailable = hg;
Load15.grid_meter_import_kWh = align(Grid15.grid_import_kWh,hg,ig,n);
Load15.grid_meter_export_kWh = align(Grid15.grid_export_kWh,hg,ig,n);
Load15.GridMeterComplete = flag(Grid15.Complete,hg,ig,n) & ...
    isfinite(Load15.grid_meter_import_kWh) & isfinite(Load15.grid_meter_export_kWh) & ...
    Load15.grid_meter_import_kWh>=0 & Load15.grid_meter_export_kWh>=0;
Load15.grid_meter_net_kWh = Load15.grid_meter_import_kWh-Load15.grid_meter_export_kWh;
Load15.grid_meter_net_kWh(~Load15.GridMeterComplete)=NaN;
Load15.grid_meter_W = 4000*Load15.grid_meter_net_kWh;
Load15.GridMeterBothDirections = Load15.GridMeterComplete & ...
    Load15.grid_meter_import_kWh>0 & Load15.grid_meter_export_kWh>0;
Load15.APIAvailable = ha;
Load15.vrm_grid_W = align(A.vrm_grid_W,ha,ia,n);
Load15.vrm_load_W = align(A.vrm_load_W,ha,ia,n);
Load15.vrm_pv_ac_in_W = align(A.vrm_pv_ac_in_W,ha,ia,n);
Load15.vrm_pv_ac_out_W = align(A.vrm_pv_ac_out_W,ha,ia,n);
Load15.MultiPlusMeasuredAC_W = align(A.multi_ac_W,ha,ia,n);
Load15.BatteryMeasuredDC_W = align(A.bat_dc_W,ha,ia,n);
Load15.BatteryChargeCounter_kWh = align(A.bat_charge_kWh,ha,ia,n);
Load15.BatteryDischargeCounter_kWh = align(A.bat_discharge_kWh,ha,ia,n);
qc = align(A.BatteryChargeQualityCode,ha,ia,n);
qd = align(A.BatteryDischargeQualityCode,ha,ia,n);
Load15.BatteryChargeCounterQuality = qc;
Load15.BatteryDischargeCounterQuality = qd;
Load15.BatteryCounterProvisional = qc==2|qd==2;
Load15.BatteryCounterBothDirections = Load15.BatteryChargeCounter_kWh>0 & ...
    Load15.BatteryDischargeCounter_kWh>0;
Load15.LoadAllocation_W = 4000*align(A.vrm_load_allocation_kWh,ha,ia,n);
qa = [align(A.alloc_Pc_QualityCode,ha,ia,n), ...
      align(A.alloc_Gc_QualityCode,ha,ia,n),align(A.alloc_Bc_QualityCode,ha,ia,n)];
Load15.LoadAllocationProvisional = any(qa==2,2);
Load15.FirmwareUpdateDay = false(n,1);
if ismember('FirmwareRegime',A.Properties.VariableNames)
    Load15.FirmwareUpdateDay(ha) = string(A.FirmwareRegime(ia(ha)))=="Update_day_excluded";
end
fprintf('VRM stage input: %s\nDC-PV stage input: %s\n',vrmFile,dcFile);
fprintf('Study grid: %s to %s UTC (exclusive), %d intervals.\n', ...
    string(Time(1)),string(Time(end)+minutes(15)),n);
%% 3. Native load and MultiPlus AC references
% Strict piecewise-linear integration, split at quarter boundaries.
% Signed MultiPlus values are retained; only load must be nonnegative.
Native15 = aggregateNative(M.Time,[double(M.load_W(:)),double(M.multi_ac_W(:))],cfg.nativeStep_s);
[hn,in] = ismember(Time,Native15.Time);
Load15.NativeLoadCoverage_s = align(Native15.LoadCoverage_s,hn,in,n);
Load15.NativeMultiPlusCoverage_s = align(Native15.MultiPlusCoverage_s,hn,in,n);
Load15.NativeLoad_W = align(Native15.Load_W,hn,in,n);
Load15.NativeMultiPlusAC_W = align(Native15.MultiPlusAC_W,hn,in,n);

%% 4. Alternative load reconstruction routes
% External grid meter + separately synchronized AC PV is the preferred balance.
% DC PV is used ONLY to infer MultiPlus flow when direct AC power is missing.
acPV = 4000*Load15.pv_ac_total_kWh;
acValid = isfinite(Load15.pv_ac_in_kWh)&isfinite(Load15.pv_ac_out_kWh)& ...
    Load15.pv_ac_in_kWh>=0&Load15.pv_ac_out_kWh>=0&isfinite(acPV)&acPV>=0;
if ismember('ACComplete',PV.Properties.VariableNames), acValid = acValid & PV.ACComplete; end
acPV(~acValid) = NaN;
dcPV = 4000*Load15.pv_dc_corrected_kWh;
dcPV(~isfinite(dcPV)|dcPV<0)=NaN;
base = Load15.grid_meter_W + acPV;
rawMeasured = base-Load15.MultiPlusMeasuredAC_W;
rawNative = base-Load15.NativeMultiPlusAC_W;
rawVRM = Load15.vrm_grid_W+Load15.vrm_pv_ac_in_W+ ...
    Load15.vrm_pv_ac_out_W-Load15.MultiPlusMeasuredAC_W;
% Effective MultiPlus output includes external DC auxiliaries exactly once.
[acFromDC,~,outsideDC] = MultiPlus_model(Load15.BatteryMeasuredDC_W-dcPV, ...
    B.SelectedModel,'dc_to_ac');
counterOK = ismember(qc,[1 2])&ismember(qd,[1 2])& ...
    isfinite(Load15.BatteryChargeCounter_kWh)&isfinite(Load15.BatteryDischargeCounter_kWh)& ...
    Load15.BatteryChargeCounter_kWh>=0&Load15.BatteryDischargeCounter_kWh>=0;
counterOK = counterOK & (qc~=2|Load15.BatteryChargeCounter_kWh==0) & ...
    (qd~=2|Load15.BatteryDischargeCounter_kWh==0);
netDC = 4000*(Load15.BatteryChargeCounter_kWh-Load15.BatteryDischargeCounter_kWh);
netDC(~counterOK)=NaN;
[acFromCounter,~,outsideCounter] = MultiPlus_model(netDC-dcPV, ...
    B.SelectedModel,'dc_to_ac');
rawDC = base-acFromDC; rawCounter = base-acFromCounter;
allocOK = all(ismember(qa,[1 2]),2);
if ~cfg.allowProvisionalAllocation,allocOK=allocOK&~Load15.LoadAllocationProvisional;end
alloc = Load15.LoadAllocation_W; alloc(~allocOK)=NaN;
Load15.LoadFromMeasuredBalance_W = rawMeasured;
Load15.LoadFromNativeBalance_W = rawNative;
Load15.LoadFromVRMBalance_W = rawVRM;
Load15.LoadFromMeasuredDC_W = rawDC;
Load15.LoadFromCounterBalance_W = rawCounter;
Load15.MultiPlusFromMeasuredDC_W = acFromDC;
Load15.MultiPlusFromCounter_W = acFromCounter;
Load15.BatteryCounterNet_W = netDC;
Load15.MeasuredDCOutsideFit = outsideDC;
Load15.CounterOutsideFit = outsideCounter;

%% 5. Source selection and quality flags
% Negative residuals are invalid as load. Keep the signed originals above.
% Direct load is a fallback before the less reliable inverse-model routes.
sourceNames = ["Measured AC balance";"Native AC balance";"Direct VRM load"; ...
    "Native VRM load";"Measured DC balance";"Historical counter balance"; ...
    "VRM allocations";"Small negative balance corrected"];
X = [rawMeasured,rawNative,Load15.vrm_load_W,Load15.NativeLoad_W, ...
    rawDC,rawCounter,alloc];
% Apply eligibility once for both regular selection and the optional correction.
eligible = X;
if ~cfg.allowProvisionalCounters, eligible(Load15.BatteryCounterProvisional,6) = NaN; end
if ~cfg.allowAllocationFallback, eligible(:,7) = NaN; end
source = zeros(n,1,'uint8');
selected = nan(n,1);
for j = 1:size(eligible,2)
    use = source==0 & isfinite(eligible(:,j)) & eligible(:,j)>=0;
    selected(use) = eligible(use,j);
    source(use) = j;
end
% Keep the originating route when a small negative balance is set to zero.
basis = source;
if cfg.allowSmallNegativeCorrection
    for j = [1 2 5 6]
        use = source==0 & eligible(:,j)<0 & eligible(:,j)>=-cfg.smallNegativeTolerance_W;
        selected(use) = 0;
        source(use) = 8;
        basis(use) = j;
    end
end
Load15.LoadBasisCode = basis;
Load15.LoadSourceCode = source;
Load15.LoadSource = repmat("Unresolved",n,1);
for j = 1:numel(sourceNames)
    Load15.LoadSource(source==j) = sourceNames(j);
end
Load15.load_W = selected;
Load15.load_kWh = selected/4000;
Load15.LoadComplete = isfinite(selected);
Load15.LoadModelled = basis==5|basis==6;
Load15.LoadProvisional = (basis==6&Load15.BatteryCounterProvisional)| ...
    (source==7&Load15.LoadAllocationProvisional);
if ismember('DCProvisionalZero',PV.Properties.VariableNames)
    inheritedZero = Load15.LoadModelled & PV.DCProvisionalZero;
    Load15.LoadProvisional = Load15.LoadProvisional | inheritedZero;
end
Load15.LoadOutsideFit = (basis==5&outsideDC)|(basis==6&outsideCounter);
Load15.LoadMixedCounter = basis==6&Load15.BatteryCounterBothDirections;
Load15.LoadNegativeCandidate = any(X(:,[1 2 5 6])<0,2);
Load15.LoadHighPower = selected>cfg.loadReviewPower_W;
Load15.LoadDisagreement = (abs(selected-Load15.vrm_load_W)>cfg.disagreementThreshold_W)| ...
    (abs(selected-Load15.NativeLoad_W)>cfg.disagreementThreshold_W)| ...
    (abs(selected-alloc)>cfg.disagreementThreshold_W);
Load15.LoadReview = ~Load15.LoadComplete|Load15.LoadModelled|source>=7| ...
    Load15.LoadProvisional|Load15.LoadOutsideFit|Load15.LoadMixedCounter| ...
    Load15.LoadHighPower|Load15.LoadDisagreement|Load15.FirmwareUpdateDay;
Load15.Review = Load15.PVReview|Load15.LoadReview|~Load15.GridMeterComplete;
Load15.SimulationComplete = Load15.PVComplete&Load15.GridMeterComplete&Load15.LoadComplete;


%% 6. Check the reconstructed demand against native VRM consumption
% The scoring population is defined by the route selected in the study year.
% Direct consumption, allocations, optional zero corrections and missing
% values cannot provide a separate check against native VRM consumption.
comparisonMask = ismember(source,[1 2 5 6]) & isfinite(Load15.NativeLoad_W);
Load15.LoadComparedToNative = comparisonMask;
Agreement = metric("Study","Selected energy balances","Selected minus native demand", ...
    Load15.NativeLoad_W,selected,comparisonMask);
% The native consumption route precedes the counter route in the hierarchy.
% Evaluate the counter candidate even when another route was selected, so
% the historical method can be assessed during the native overlap.
counterComparison = isfinite(eligible(:,6)) & isfinite(Load15.NativeLoad_W);
if ismember('DCSourceCode',PV.Properties.VariableNames)
    counterComparison = counterComparison & PV.DCSourceCode~=6; % DC PV inferred from MultiPlus AC
end
Agreement = [Agreement;metric("Study","Eligible battery counters","Counter balance minus native demand", ...
    Load15.NativeLoad_W,rawCounter,counterComparison)];
split = classifyQuarters(Time,M.Time,B.cfg.validationStart,B.cfg.testStart);
Load15.LoadSplit = split;
labels = ["External grid / measured AC","External grid / native AC", ...
    "Direct VRM load","VRM-only AC balance","External grid / measured DC", ...
    "External grid / counter balance","VRM allocation","Selected load (diagnostic)"];
Y = [rawMeasured,rawNative,Load15.vrm_load_W,rawVRM,rawDC,rawCounter,alloc,selected];
Validation = table(); MatchedValidation = table(); GridComparison = table();
matchedRoutes = [1 3 4 5 6];
for period = ["Train","Validation","Test"]
    for subset = ["All","Mixed battery counter","Nonmixed battery counter"]
        mask = split==period;
        if subset=="Mixed battery counter"
            mask = mask & Load15.BatteryCounterBothDirections;
        elseif subset=="Nonmixed battery counter"
            mask = mask & counterOK & ~Load15.BatteryCounterBothDirections;
        end
        for j = 1:size(Y,2)
            routeMask = mask;
            if j==size(Y,2), routeMask = mask & comparisonMask; end
            row = metric(period,subset,labels(j),Load15.NativeLoad_W,Y(:,j),routeMask);
            Validation = [Validation;row]; %#ok<AGROW>
        end
        common = mask & all(isfinite(Y(:,matchedRoutes)),2);
        for j = matchedRoutes
            row = metric(period,subset,labels(j),Load15.NativeLoad_W,Y(:,j),common);
            MatchedValidation = [MatchedValidation;row]; %#ok<AGROW>
        end
    end
    row = metric(period,"All","VRM grid versus external grid", ...
        Load15.grid_meter_W,Load15.vrm_grid_W,split==period);
    GridComparison = [GridComparison;row]; %#ok<AGROW>
end
Load15.MeasuredACClosureResidual_W = rawMeasured-selected;
% A measured-AC balance closes by construction when that route was selected.
Load15_sim = Load15([],:);
if all(Load15.SimulationComplete), Load15_sim = Load15; end

%% 7. Summarise source coverage, energy and calendar totals
allNames = ["Unresolved";sourceNames];
SourceSummary = table();
for j = 0:numel(sourceNames)
    use = source==j;
    row = table(j,allNames(j+1),nnz(use),100*mean(use), ...
        knownSum(Load15.load_kWh(use)),nnz(use & Load15.LoadReview), ...
        'VariableNames',{'Code','Source','Intervals','Share_pct','KnownLoad_kWh','ReviewIntervals'});
    SourceSummary = [SourceSummary;row]; %#ok<AGROW>
end
assert(sum(SourceSummary.Intervals)==n,'Load source counts do not account for the study grid.');
knownEnergy = knownSum(Load15.load_kWh);
if isfinite(knownEnergy)
    assert(abs(sum(SourceSummary.KnownLoad_kWh,'omitnan')-knownEnergy)<=1e-9*max(1,knownEnergy), ...
        'Energy assigned to the selected sources does not sum to known demand.');
end
Summary = table(Time(1),Time(end)+minutes(15),n,nnz(Load15.PVComplete), ...
    nnz(Load15.GridMeterComplete),nnz(Load15.LoadComplete),nnz(Load15.SimulationComplete), ...
    nnz(Load15.LoadReview),knownEnergy,all(Load15.SimulationComplete), ...
    'VariableNames',{'StartUTC','EndUTCExclusive','Intervals','PVComplete','GridComplete', ...
    'LoadComplete','SimulationComplete','LoadReviewIntervals','KnownLoad_kWh','ReadyNumericSimulation'});
Daily = periodReport(Load15,'day');
Monthly = periodReport(Load15,'month');
MonthlyLocal = periodReport(Load15,'month',cfg.localZone);
Unresolved = Load15(~Load15.SimulationComplete,:);
Review = Load15(Load15.LoadReview,:);
% Retain every signed candidate in the audit, including negative balances.
CandidateAudit = table(labels(1:7)',sum(isfinite(Y(:,1:7)),1)', ...
    sum(Y(:,1:7)<0,1)',sum(Y(:,1:7)>cfg.loadReviewPower_W,1)', ...
    'VariableNames',{'Method','FiniteIntervals','NegativeIntervals','HighPowerIntervals'});
disp(Summary); disp(SourceSummary); disp(Agreement);
testRows = MatchedValidation.Split=="Test" & MatchedValidation.Intervals>0;
if any(testRows), disp(MatchedValidation(testRows,:)); end
if ~isempty(Unresolved)
    warning('Unresolved simulation inputs in %d intervals. Inspect Unresolved in Load_reconstructed.mat.',height(Unresolved));
end
fprintf('Demand intervals flagged for review: %d.\n',nnz(Load15.LoadReview));

%% 8. Save the simulation input, diagnostics and Chapter 4 results
if ~isfolder(out),mkdir(out);end
Metadata=struct('TimeZone','UTC','TimestampConvention','Interval start','IntervalSeconds',900, ...
    'Scope','Historical aggregate AC demand including flexible loads; no demand response model.', ...
    'Balance','Grid import minus export plus AC PV minus MultiPlus AC absorption.', ...
    'CounterRoute','Battery terminal charge minus discharge minus DC PV; inverse effective MultiPlus model.', ...
    'Validation','Native VRM load is shared telemetry; balance-derived demand makes later grid replay partly circular.', ...
    'SourceFiles',{{fullfile('VRM_Preprocessing','api_results','VRM_API_preprocessed.mat'), ...
    fullfile('Grid_Meter_Preprocessing','grid_meter_results','Grid_Meter_preprocessed.mat'), ...
    fullfile('DC_PV_Reconstruction','dc_pv_results','DC_PV_corrected.mat'), ...
    fullfile('MultiPlus_Modelling','multiplus_results','MultiPlus_model_parameters.mat')}});
Metadata.VRMRunID = vrmRunID;
Metadata.LocalZone = cfg.localZone;
Metadata.StudyPeriodSource = 'DC15.Time from DC_PV_reconstruction';
Metadata.Agreement = 'Selected uncorrected balances and a separate counter-route check against complete native load within the study grid.';
ThesisMetrics = thesisReport(Load15,SourceSummary,Agreement,cfg);
matFile = fullfile(out,'Load_reconstructed.mat');
temporary = [tempname(out) '.mat'];
try
    save(temporary,'Load15','Load15_sim','Native15','Summary','SourceSummary', ...
        'CandidateAudit','Validation','MatchedValidation','GridComparison','Agreement', ...
        'Daily','Monthly','MonthlyLocal','Unresolved','Review','ThesisMetrics','Metadata','cfg','-v7.3');
    [ok,message] = movefile(temporary,matFile,'f');
    assert(ok,'Could not publish %s: %s',matFile,message);
catch problem
    removeTemp(temporary);
    rethrow(problem);
end
if cfg.writeCSV
    reports = {Load15,Summary,SourceSummary,CandidateAudit,Validation,MatchedValidation, ...
        GridComparison,Agreement,Daily,Monthly,MonthlyLocal,Unresolved,Review};
    names = ["Load15","Summary","SourceSummary","CandidateAudit","Validation","MatchedValidation", ...
        "GridComparison","Agreement","Daily","Monthly","MonthlyLocal","Unresolved","Review"];
    for j = 1:numel(names)
        writetable(reports{j},fullfile(out,names(j)+".csv"));
    end
end
if cfg.writeThesisResults
    publishResults(ThesisMetrics,fullfile(project,cfg.thesisResultsFolder));
end

%% 9. Export the monthly household demand figure for the thesis
% This section also runs on its own in a fresh MATLAB session.
if exist('MonthlyLocal','var') && exist('out','var') && exist('cfg','var') && ...
        isfield(cfg,'savePlots') && isfield(cfg,'makePlots')
    if cfg.makePlots || cfg.savePlots
        plotMonthlyDemand(MonthlyLocal,out,cfg,false);
    end
else
    stageFolder = fileparts(mfilename('fullpath'));
    if isempty(stageFolder), stageFolder = pwd; end
    monthlyMat = fullfile(stageFolder,'load_results','Load_reconstructed.mat');
    if ~isfile(monthlyMat)
        [matName,matFolder] = uigetfile('*.mat','Select load_results/Load_reconstructed.mat');
        if isequal(matName,0), return; end
        monthlyMat = fullfile(matFolder,matName);
    end
    savedMonthly = load(monthlyMat,'MonthlyLocal');
    assert(isfield(savedMonthly,'MonthlyLocal'),'MonthlyLocal is missing from %s. Select the V6 load reconstruction result.',monthlyMat);
    plotMonthlyDemand(savedMonthly.MonthlyLocal,fileparts(monthlyMat),struct('makePlots',true,'savePlots',true),false);
end

%% 10. Plot the study profile and matched VRM comparisons
if cfg.makePlots
    plotTime = Time; plotTime.TimeZone = cfg.localZone;
    f = stageFigure('Household demand reconstruction',14);
    tiledlayout(f,3,1,'TileSpacing','compact');
    nexttile; plot(plotTime,selected/1000); grid on; ylabel('Demand [kW]');
    ax = nexttile;
    demandLines = plot(ax,plotTime,[selected,Load15.vrm_load_W,Load15.NativeLoad_W]/1000);
    grid(ax,'on'); ylabel(ax,'Demand [kW]');
    legend(ax,demandLines,{'Selected demand','VRM quarter-hour','Native VRM'},'Location','best');
    nexttile; stairs(plotTime,double(source)); grid on; yticks(0:8);
    yticklabels(allNames); ylim([-.3 8.3]); title('Selected source');
    saveFigure(f,out,'Load_sources',cfg);

    f = stageFigure('Household demand candidates against native consumption',13);
    tiledlayout(f,2,2,'TileSpacing','compact');
    for j = [1 3 5 6]
        ax = nexttile;
        use = isfinite(Load15.NativeLoad_W) & isfinite(Y(:,j));
        if any(use)
            measured = Load15.NativeLoad_W(use);
            candidate = Y(use,j);
            scatter(ax,measured,candidate,5,'.'); hold(ax,'on');
            limits = [min([0;measured;candidate]),max([1;measured;candidate])];
            plot(ax,limits,limits,'k--');
        else
            text(ax,.5,.5,'No matched study intervals','Units','normalized','HorizontalAlignment','center');
        end
        grid(ax,'on'); xlabel(ax,'Native VRM demand [W]'); ylabel(ax,'Candidate [W]'); title(ax,labels(j));
    end
    saveFigure(f,out,'Load_validation',cfg);
    plotMonthlyDemand(MonthlyLocal,out,cfg,true);
    plotComparisonWeek(Load15,plotTime,out,cfg);
end
fprintf('Results saved in %s\n',out);

%% Local functions
function requireFields(T,fields,name)
    assert(istable(T),'Expected a table for %s.',name);
    missing = setdiff(fields,T.Properties.VariableNames,'stable');
    assert(isempty(missing),'%s missing fields: %s',name,strjoin(missing,', '));
end
function t = utc(t)
    assert(isdatetime(t) && ~isempty(t.TimeZone) && all(~isnat(t)), ...
        'Expected valid timestamps with a time zone.');
    t = t(:);
    t.TimeZone = 'UTC';
end
function checkGrid(t,continuous)
    assert(all(seconds(diff(t))>0) && all(mod(round(posixtime(t)*1000),900000)==0), ...
        'Expected unique increasing UTC quarter-hour starts.');
    if continuous
        assert(~isempty(t) && all(seconds(diff(t))==900),'The DC-PV study grid must be complete and continuous.');
    end
end
function x = align(v,ok,ix,n)
    x = nan(n,1);
    x(ok) = double(v(ix(ok)));
end
function x = flag(v,ok,ix,n)
    x = false(n,1);
    x(ok) = logical(v(ix(ok)));
end
function id = checkRunIDs(V,D,B)
    stages = {V,D,B};
    ids = strings(1,3);
    for j = 1:3
        if isfield(stages{j},'Metadata') && isfield(stages{j}.Metadata,'VRMRunID')
            ids(j) = string(stages{j}.Metadata.VRMRunID);
        end
    end
    available = ids~="";
    assert(numel(unique(ids(available)))<=1, ...
        'VRM run IDs differ. Use DC-PV and MultiPlus outputs from the selected VRM run.');
    if any(~available)
        warning('A stage MAT lacks VRMRunID. Its provenance could not be checked.');
    end
    id = ids(1);
end
function split = classifyQuarters(t,native,valStart,testStart)
    finish = t+minutes(15);
    split = repmat("Outside native period",size(t));
    if isempty(native), return; end
    inside = t>=native(1) & finish<=native(end);
    split(inside & finish<=valStart) = "Train";
    split(inside & t>=valStart & finish<=testStart) = "Validation";
    split(inside & t>=testStart) = "Test";
    split(inside & ((t<valStart & finish>valStart) | (t<testStart & finish>testStart))) = "Crosses split";
end
function R = metric(split,subset,method,ref,pred,mask)
    use = mask & isfinite(ref) & isfinite(pred);
    measured = ref(use);
    predicted = pred(use);
    error_W = predicted-measured;
    mae = NaN; rmse = NaN; bias = NaN; r2 = NaN;
    measured_kWh = NaN; predicted_kWh = NaN; relativeError = NaN;
    if any(use)
        mae = mean(abs(error_W));
        rmse = sqrt(mean(error_W.^2));
        bias = mean(error_W);
        measured_kWh = sum(measured)/4000;
        predicted_kWh = sum(predicted)/4000;
        if measured_kWh~=0
            relativeError = 100*(predicted_kWh-measured_kWh)/measured_kWh;
        end
        varianceSum = sum((measured-mean(measured)).^2);
        if varianceSum>0, r2 = 1-sum(error_W.^2)/varianceSum; end
    end
    R = table(split,subset,method,nnz(use),mae,rmse,bias,r2, ...
        measured_kWh,predicted_kWh,predicted_kWh-measured_kWh,relativeError, ...
        'VariableNames',{'Split','Subset','Method','Intervals','MAE_W','RMSE_W', ...
        'Bias_W','R2','Reference_kWh','Candidate_kWh','Error_kWh','Error_pct'});
end
function e = knownSum(x)
    x = x(isfinite(x));
    e = NaN;
    if ~isempty(x), e = sum(x); end
end
function Q = aggregateNative(t,powers,step)
    % Integrate each channel separately. A gap in one channel need not
    % invalidate a complete quarter in the other. Keep both signs for AC.
    fields = {'Time','LoadCoverage_s','MultiPlusCoverage_s','Load_W','MultiPlusAC_W'};
    if isempty(t)
        Q = table(t,zeros(0,1),zeros(0,1),nan(0,1),nan(0,1),'VariableNames',fields);
        return
    end
    epoch = round(posixtime(t)*1000)/1000;
    base = floor(epoch(1)/900)*900;
    n = floor((epoch(end)-base)/900)+1;
    spacing = diff(epoch);
    means = nan(n,2); coverage = zeros(n,2);
    for j = 1:2
        power = powers(:,j);
        valid = isfinite(power);
        if j==1, valid = valid & power>=0; end
        i = find(spacing>=step(1) & spacing<=step(2) & valid(1:end-1) & valid(2:end));
        if isempty(i), continue; end
        bin = floor((epoch(i)-base)/900)+1;
        first = min(epoch(i+1),base+bin*900)-epoch(i);
        second = spacing(i)-first;
        midPower = power(i)+(power(i+1)-power(i)).*first./spacing(i);
        crosses = second>0;
        bins = [bin;bin(crosses)+1];
        coverage(:,j) = accumarray(bins,[first;second(crosses)],[n 1]);
        firstEnergy = first.*(power(i)+midPower)/2;
        secondEnergy = second.*(midPower+power(i+1))/2;
        energy_Ws = accumarray(bins,[firstEnergy;secondEnergy(crosses)],[n 1]);
        complete = abs(coverage(:,j)-900)<=1e-4;
        means(complete,j) = energy_Ws(complete)/900;
    end
    Time = datetime(base+(0:n-1)'*900,'ConvertFrom','posixtime','TimeZone','UTC');
    Q = table(Time,coverage(:,1),coverage(:,2),means(:,1),means(:,2),'VariableNames',fields);
end
function R = periodReport(T,period,zone)
    if nargin<3, zone = 'UTC'; end
    local = T.Time; local.TimeZone = zone;
    [starts,~,group] = unique(dateshift(local,'start',period));
    R = table();
    for j = 1:numel(starts)
        begin = starts(j);
        if strcmp(period,'day'), finish = begin+caldays(1); else, finish = begin+calmonths(1); end
        use = group==j;
        expected = seconds(finish-begin)/900;
        resolved = nnz(use & T.LoadComplete);
        ready = nnz(use & T.SimulationComplete);
        known = knownSum(T.load_kWh(use));
        full = NaN;
        if resolved==expected, full = known; end
        beginUTC = begin; finishUTC = finish;
        beginUTC.TimeZone = 'UTC'; finishUTC.TimeZone = 'UTC';
        row = table(beginUTC,finishUTC,expected,nnz(use),resolved,ready, ...
            100*resolved/expected,100*ready/expected,known,full,nnz(use & T.LoadReview), ...
            nnz(use & T.LoadModelled),nnz(use & T.LoadProvisional), ...
            'VariableNames',{'PeriodStartUTC','PeriodEndUTCExclusive','ExpectedIntervals', ...
            'GridIntervals','LoadIntervals','SimulationIntervals','LoadCoverage_pct', ...
            'SimulationCoverage_pct','KnownLoad_kWh','CompletePeriodLoad_kWh', ...
            'ReviewIntervals','ModelledIntervals','ProvisionalIntervals'});
        if nargin==3
            row.PeriodStartLocal = begin;
            row.PeriodEndLocalExclusive = finish;
        end
        R = [R;row]; %#ok<AGROW>
    end
end
function f = stageFigure(name,height_cm)
    f = figure('Name',name,'Color','white','Units','centimeters','Position',[2 2 17 height_cm]);
end
function saveFigure(f,out,name,cfg)
    if cfg.savePlots
        path = fullfile(out,[name '.png']);
        exportgraphics(f,path,'Resolution',300);
        info = dir(path);
        assert(~isempty(info) && info.bytes>0,'PNG export did not create %s.',path);
        fprintf('Figure saved: %s\n',path);
        savefig(f,fullfile(out,[name '.fig']));
    end
end
function s = stampUTC(t)
    t.TimeZone = 'UTC';
    t.Format = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    s = string(t);
end
function publishResults(T,folder)
    if ~isfolder(folder), mkdir(folder); end
    dest = fullfile(folder,'Load_reconstruction.csv');
    temp = [tempname(folder) '.csv'];
    cleanup = onCleanup(@() removeTemp(temp)); %#ok<NASGU>
    writetable(T,temp,'Encoding','UTF-8','QuoteStrings',false);
    [ok,message] = movefile(temp,dest,'f');
    assert(ok,'Could not publish %s: %s',dest,message);
    fprintf('Chapter 4 thesis results: %s\n',dest);
end
function removeTemp(file)
    if isfile(file), delete(file); end
end
function T = thesisReport(L,sources,agreement,cfg)
    T = table('Size',[0 8],'VariableTypes', ...
        {'string','double','string','string','string','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context','PeriodStartUTC','PeriodEndUTCExclusive','GeneratedUTC'});
    begin = stampUTC(L.Time(1)); finish = stampUTC(L.Time(end)+minutes(15));
    generated = stampUTC(datetime('now','TimeZone','UTC'));
    n = height(L);
    add("ExpectedQuarters",n,"quarters","%d","Complete synchronized study grid");
    add("DirectVRMQuarters",nnz(isfinite(L.vrm_load_W) & L.vrm_load_W>=0),"quarters","%d","Available quarter-hour consumption before source selection");
    add("ResolvedQuarters",nnz(L.LoadComplete),"quarters","%d","Resolved demand intervals");
    add("ResolvedPct",100*mean(L.LoadComplete),"percent","%.2f","Resolved share of the requested study grid");
    add("ReadyQuarters",nnz(L.SimulationComplete),"quarters","%d","Demand and PV and external grid complete");
    add("SimulationReady",double(all(L.SimulationComplete)),"flag","%d","Full study input available for simulation");
    add("KnownLoadKWh",knownSum(L.load_kWh),"kWh","%.2f","Demand summed over resolved intervals");
    total = NaN;
    if all(L.LoadComplete), total = sum(L.load_kWh)/1000; end
    add("StudyLoadMWh",total,"MWh","%.2f","Demand over the complete study period");
    add("ProvisionalQuarters",nnz(L.LoadProvisional),"quarters","%d","Selected demand with a provisional input");
    add("AllowCounterZeros",double(cfg.allowProvisionalCounters),"flag","%d","Provisional battery counter zeros eligible");
    add("AllowAllocation",double(cfg.allowAllocationFallback),"flag","%d","VRM consumption allocations eligible");
    add("AllowAllocationZeros",double(cfg.allowProvisionalAllocation),"flag","%d","Provisional component allocations eligible");
    add("AllowNegativeCorrection",double(cfg.allowSmallNegativeCorrection),"flag","%d","Small negative balance correction enabled");
    add("NegativeToleranceW",cfg.smallNegativeTolerance_W,"W","%g","Maximum negative magnitude for optional zero correction");
    tags = ["Unresolved","MeasuredAC","NativeAC","DirectVRM","NativeVRM","MeasuredDC","CounterDC","Allocation","CorrectedZero"];
    assert(isequal(sources.Code,(0:numel(tags)-1)') && sum(sources.Intervals)==n,'Invalid source ledger.');
    for j=1:numel(tags)
        add(tags(j)+"Count",sources.Intervals(j),"quarters","%d",sources.Source(j));
        add(tags(j)+"SharePct",sources.Share_pct(j),"percent","%.2f",sources.Source(j));
    end
    tags = ["Balance","Counter"];
    for j = 1:numel(tags)
        add(tags(j)+"CompareCount",agreement.Intervals(j),"quarters","%d",agreement.Method(j));
        add(tags(j)+"CompareMAEW",agreement.MAE_W(j),"W","%.2f",agreement.Method(j));
        add(tags(j)+"CompareBiasW",agreement.Bias_W(j),"W","%.2f",agreement.Method(j));
    end

    function add(key,value,unit,fmt,context)
        display = "NA";
        if isfinite(value), display = string(sprintf(fmt,value)); end
        T(end+1,:) = {key,value,unit,display,context,begin,finish,generated};
    end
end

function plotComparisonWeek(T,time,out,cfg)
    f = stageFigure('Balance-derived and reported household demand',7.5);
    ax = axes('Parent',f);
    paired = T.LoadComparedToNative;
    if any(paired)
        % Largest paired sample count, earliest window on a tie. Select by
        % coverage alone. A shorter study uses the full available grid.
        width = min(height(T),7*24*4);
        running = [0;cumsum(double(paired))];
        counts = running(1+width:end)-running(1:end-width);
        [~,first] = max(counts);
        rows = (first:first+width-1)';
        series = [T.load_W(rows),T.NativeLoad_W(rows)]/1000;
        series(~paired(rows),:) = NaN;
        plot(ax,time(rows),series(:,1),'.-','Color',[0.00 .42 .44],'LineWidth',1.2,'MarkerSize',3);
        hold(ax,'on');
        plot(ax,time(rows),series(:,2),'.--','Color',[.63 .29 .14],'LineWidth',1.0,'MarkerSize',3);
        xlim(ax,[time(rows(1)),time(rows(end))+minutes(15)]);
        if width>=96, xtickformat(ax,'dd MMM'); end
        legend(ax,{'Balance-derived demand','Native VRM consumption'}, ...
            'Orientation','horizontal','Location','northoutside','Box','off');
        ylabel(ax,'Quarter-hour mean power [kW]'); grid(ax,'on');
    else
        axis(ax,'off');
        text(ax,.5,.5,'No matched balance and native consumption in the study period.', ...
            'Units','normalized','HorizontalAlignment','center');
    end
    saveFigure(f,out,'Load_comparison_week',cfg);
end

function plotMonthlyDemand(M,out,cfg,showCoverage)
    months = (1:height(M))';
    energy = M.KnownLoad_kWh/1000;
    complete = M.LoadIntervals==M.GridIntervals;
    energy(~complete) = NaN;
    shown = 1:ceil(height(M)/12):height(M);
    monthLabels = string(M.PeriodStartLocal(shown),'MMM yyyy','en_US');

    if ~showCoverage
        f = stageFigure('Monthly household demand',7.5);
        if ~cfg.makePlots, f.Visible = 'off'; end
        layout = tiledlayout(f,1,1,'Padding','compact');
        ax = nexttile(layout);
        drawDemandBars(ax);
        xticklabels(ax,monthLabels); xtickangle(ax,35);
        saveFigure(f,out,'Load_monthly_demand',cfg);
        if ~cfg.makePlots, close(f); end
        return
    end

    f = stageFigure('Monthly household demand and coverage',10);
    layout = tiledlayout(f,2,1,'Padding','compact','TileSpacing','compact');
    ax = nexttile(layout);
    drawDemandBars(ax);
    xticklabels(ax,{});
    cov = nexttile(layout);
    pct = 100*[M.LoadIntervals,M.SimulationIntervals]./M.GridIntervals;
    plot(cov,months,pct(:,1),'-o',months,pct(:,2),'--x'); ylim(cov,[0 105]);
    ylabel(cov,'Coverage [%]'); grid(cov,'on');
    legend(cov,{'Demand','All simulation inputs'},'Orientation','horizontal','Location','south','Box','off');
    xlim(cov,[.5 height(M)+.5]); xticks(cov,months(shown));
    xticklabels(cov,monthLabels); xtickangle(cov,35);
    saveFigure(f,out,'Load_monthly',cfg);

    function drawDemandBars(target)
        bar(target,months,energy,.72,'FaceColor',[.00 .42 .44],'EdgeColor','none');
        if any(~complete)
            hold(target,'on');
            mark = plot(target,months(~complete),zeros(nnz(~complete),1),'kx','Clipping','off');
            legend(target,mark,{'Incomplete demand coverage'},'Location','northwest','Box','off');
        end
        xlim(target,[.5 height(M)+.5]); xticks(target,months(shown));
        ylabel(target,'Demand [MWh]'); grid(target,'on');
    end
end
