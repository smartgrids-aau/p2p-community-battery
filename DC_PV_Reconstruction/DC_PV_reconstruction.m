%% DC-coupled PV reconstruction and validation
% Purpose      Reconstruct the PV energy delivered to the DC bus in each
%              study quarter-hour for use in household demand reconstruction.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place in DC_PV_Reconstruction and run the complete script after
%              VRM_API_preprocessing.m, AC_PV_synchronization.m,
%              ChargeController_model_identification.m and MultiPlus_model_identification.m.
%              Section 1 controls project selection, source selection, plots and export.
%              Set cfg.selectProjectFolder = true to choose the V6 project folder.
% Input        VRM_Preprocessing/api_results/VRM_API_preprocessed.mat supplies
%              API15 and the native controller output readings in measurements.
%              AC_PV_Preprocessing/ac_pv_results/AC_PV_synchronized.mat supplies
%              the study grid and synchronized AC generation in ACPV15.
%              ChargeController_model_parameters.mat and MultiPlus_model_parameters.mat
%              supply the fitted models used by the two converter functions.
% Output       dc_pv_results/DC_PV_corrected.mat contains DC15 for household
%              demand reconstruction. DC15_sim contains the full study grid
%              when every quarter-hour has both an AC and a DC generation value.
%              SourceSummary counts the intervals supplied by each source.
%              ArchiveValidation compares estimates with integrated native output.
%              thesis_results/DC_PV_reconstruction.csv supplies the Chapter 4
%              values (LaTeX dataset name DCPV). Section 9 also exports the
%              DC quarter-hour energy profile, annual shares and monthly AC/DC bars.
% Conventions  Native readings are UTC point samples. Quarter-hour timestamps
%              mark the interval start. Power is in W and energy is in kWh.
%              DC PV is measured at the controller output. Battery charging
%              and MultiPlus AC absorption are positive.
% Quality      Prefer reported quarter-hour DC output, then native output with
%              900 seconds of coverage. Where both are unavailable, estimate
%              output from PV input power or interval yield. Flag provisional
%              yield zeros and retain unresolved intervals. The DC bus balance
%              is a diagnostic unless cfg.allowBalanceFallback is enabled.
% API manual   https://vrm-api-docs.victronenergy.com/
% AI support   AI tools assisted with restructuring, documenting source selection
%              and coverage checks, and implementing the thesis results export.
clearvars; clc; close all;

%% 1. Locate the synchronized data and fitted converters
cfg.selectProjectFolder = false;     % true opens a picker for the V6 root
cfg.allowProvisionalYieldZero = true;
cfg.allowBalanceFallback = false;    % the DC-bus residual is diagnostic by default
cfg.disagreementThreshold_W = 100;   % comparison threshold for review
cfg.makePlots = true;
cfg.savePlots = true;
cfg.acColour = [0.00 0.43 0.44];     % AC-coupled PV (teal)
cfg.dcColour = [0.77 0.47 0.10];     % DC-coupled PV (ochre)
cfg.writeCSV = true;                 % detailed stage reports
cfg.writeThesisResults = true;       % independent of detailed CSVs and figures
cfg.thesisResultsFolder = 'thesis_results';
scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save the script in DC_PV_Reconstruction first.');
project = fileparts(scriptFolder);
if cfg.selectProjectFolder
    project = uigetdir(project,'Select the V6 project folder containing VRM_Preprocessing');
    if isequal(project,0), fprintf('DC-PV reconstruction cancelled.\n'); return; end
end
vrmFile = fullfile(project,'VRM_Preprocessing','api_results','VRM_API_preprocessed.mat');
acFile = fullfile(project,'AC_PV_Preprocessing','ac_pv_results','AC_PV_synchronized.mat');
ccDir = fullfile(project,'ChargeController_Modelling');
ccFile = fullfile(ccDir,'charge_controller_results','ChargeController_model_parameters.mat');
mpDir = fullfile(project,'MultiPlus_Modelling');
mpFile = fullfile(mpDir,'multiplus_results','MultiPlus_model_parameters.mat');
out = fullfile(project,'DC_PV_Reconstruction','dc_pv_results');
requiredFiles = {vrmFile, acFile, ccFile, mpFile, ...
    fullfile(ccDir,'ChargeController_model.m'),fullfile(mpDir,'MultiPlus_model.m')};
for j = 1:numel(requiredFiles)
    assert(isfile(requiredFiles{j}),'Missing V6 stage file: %s',requiredFiles{j});
end
addpath(ccDir,mpDir);
V = load(vrmFile,'API15','measurements','Metadata');
P = load(acFile,'ACPV15','cfg');
C = load(ccFile,'SelectedModel','Metadata','cfg');
B = load(mpFile,'SelectedModel','Metadata');
assert(all(isfield(V,{'API15','measurements'})) && isfield(P,'ACPV15'), ...
    'Expected API15 and native measurements from VRM and ACPV15 from AC-PV synchronization.');
assert(all(isfield(C,{'SelectedModel','cfg'})) && isfield(B,'SelectedModel'), ...
    'Run the V6 charge-controller and MultiPlus identification scripts first.');
vrmRunID = checkRunIDs(V,C,B);
cfg.localZone = 'Europe/Vienna';
if isfield(P,'cfg') && isfield(P.cfg,'startDate') && ~isempty(P.cfg.startDate.TimeZone)
    cfg.localZone = P.cfg.startDate.TimeZone;
end
A = V.API15; M = V.measurements; DC15 = P.ACPV15;
clear V P
requireFields(A,{'Time','mppt_dc_W','mppt_input_W','mppt_yield_kWh','MPPTYieldQualityCode','bat_dc_W','multi_ac_W'},'API15');
assert(istable(M) && ~isempty(M), ...
    'Native measurements are empty in %s. Select the unified V6 MAT with native Graph data.',vrmFile);
requireFields(M,{'Time','mppt_dc_W'},'measurements');
requireFields(DC15,{'Time','pv_ac_in_kWh','pv_ac_out_kWh','pv_ac_total_kWh','Complete','Review'},'ACPV15');
A.Time = utc(A.Time); M.Time = utc(M.Time); DC15.Time = utc(DC15.Time);
checkQuarterGrid(A.Time); checkQuarterGrid(DC15.Time);
assert(~isempty(M.Time)&&all(seconds(diff(M.Time))>0),'Native times must increase strictly.');
assert(isfield(C.cfg,'validationStart')&&isfield(C.cfg,'testStart'),'ChargeController split dates missing.');
validationStart = C.cfg.validationStart; testStart = C.cfg.testStart;
assert(validationStart<testStart,'Invalid split in the charge-controller parameter file.');
% Earlier parameter files used the original 50--70 s integration rule.
cfg.nativeStep_s = [50 70];
if isfield(C.cfg,'validStep_s'), cfg.nativeStep_s = C.cfg.validStep_s; end
validateattributes(cfg.nativeStep_s,{'numeric'},{'vector','numel',2,'positive','finite','<=',900});
assert(cfg.nativeStep_s(1)<=cfg.nativeStep_s(2),'Invalid native integration step limits.');
fprintf('VRM stage input: %s\nAC-PV study grid: %s\n',vrmFile,acFile);
Time = DC15.Time; n = height(DC15);
[hasAPI,ia] = ismember(Time,A.Time);
assert(any(hasAPI),'AC PV and VRM grids do not overlap.');
acEnergy = [DC15.pv_ac_in_kWh, DC15.pv_ac_out_kWh, DC15.pv_ac_total_kWh];
DC15.ACComplete = DC15.Complete & all(isfinite(acEnergy) & acEnergy>=0,2);
DC15.ACReview = DC15.Review;
DC15.APIAvailable = hasAPI;

%% 2. Standardized source channels (legacy VRM names only at interface)
DC15.ChargeControllerDirect_W = align(A.mppt_dc_W,hasAPI,ia,n);
DC15.ChargeControllerInput_W = align(A.mppt_input_W,hasAPI,ia,n);
DC15.ChargeControllerYield_kWh = align(A.mppt_yield_kWh,hasAPI,ia,n);
DC15.ChargeControllerYieldQualityCode = align(A.MPPTYieldQualityCode,hasAPI,ia,n);
DC15.BatteryDC_W = align(A.bat_dc_W,hasAPI,ia,n);
DC15.MultiPlusAC_W = align(A.multi_ac_W,hasAPI,ia,n);
DC15.BatteryBothDirections = alignOptionalFlag(A,'BothDirections',hasAPI,ia,n);
DC15.VRMReview = alignOptionalFlag(A,'Review',hasAPI,ia,n);
DC15.VRMFirmwareUpdateDay = false(n,1);
if ismember('FirmwareRegime',A.Properties.VariableNames)
    DC15.VRMFirmwareUpdateDay(hasAPI) = string(A.FirmwareRegime(ia(hasAPI)))=="Update_day_excluded";
end

%% 3. Native direct reference on complete UTC quarters
% Direct output alone determines support, independent of input/model availability.
Native15 = aggregateNative(M.Time,double(M.mppt_dc_W(:)),cfg.nativeStep_s);
[hasNative,in] = ismember(Time,Native15.Time);
DC15.NativeCoverage_s = align(Native15.Coverage_s,hasNative,in,n);
DC15.NativeDirect_W = align(Native15.Power_W,hasNative,in,n);

%% 4. Alternative DC output candidates
% Negative and nonfinite source values remain invalid, not silently clipped.
% Evaluate the models once on their own grid. The same candidates are used
% for selection in the study period and for checks over the full VRM overlap.
apiDirect = validGeneration(A.mppt_dc_W);
[apiInput,~,apiInputOutside] = ChargeController_model(A.mppt_input_W,C.SelectedModel);
[apiYield,~,apiYieldOutside] = ChargeController_model(4000*A.mppt_yield_kWh,C.SelectedModel);
apiReturned = A.MPPTYieldQualityCode==1;
apiProvisional = A.MPPTYieldQualityCode==2 & A.mppt_yield_kWh==0;
apiReturnedYield = apiYield;
apiReturnedYield(~apiReturned) = NaN;
apiAllYield = apiYield;
apiAllYield(~(apiReturned | apiProvisional)) = NaN;
% Effective MultiPlus output already includes the external DC auxiliaries.
[apiMultiDC,~,apiBalanceOutside] = MultiPlus_model(A.multi_ac_W,B.SelectedModel,'ac_to_dc');
apiBalance = A.bat_dc_W-apiMultiDC;
labels = ["API direct","PVP model","dYU model (returned)", ...
    "dYU model (including provisional zero)","DC bus balance (signed)"];
archiveCandidates = [apiDirect,apiInput,apiReturnedYield,apiAllYield,apiBalance];
X = nan(n,numel(labels));
X(hasAPI,:) = archiveCandidates(ia(hasAPI),:);
Direct = X(:,1);
Native = validGeneration(DC15.NativeDirect_W);
InputModel = X(:,2);
YieldReturned = X(:,3);
yieldProvisional = DC15.ChargeControllerYieldQualityCode==2 & DC15.ChargeControllerYield_kWh==0;
YieldProvisional = X(:,4);
YieldProvisional(~yieldProvisional) = NaN;
BalanceRaw = X(:,5);
Balance = validGeneration(BalanceRaw);
inputOutside = false(n,1); yieldOutside = false(n,1); balanceOutside = false(n,1);
inputOutside(hasAPI) = apiInputOutside(ia(hasAPI));
yieldOutside(hasAPI) = apiYieldOutside(ia(hasAPI));
balanceOutside(hasAPI) = apiBalanceOutside(ia(hasAPI));
DC15.DCFromDirect_W = Direct;
DC15.DCFromNative_W = Native;
DC15.DCFromInput_W = InputModel;
DC15.DCFromYield_W = YieldReturned;
DC15.DCFromProvisionalYield_W = YieldProvisional;
DC15.DCFromBalanceRaw_W = BalanceRaw;
DC15.DCFromBalance_W = Balance;
DC15.InputOutsideFit = inputOutside;
DC15.YieldOutsideFit = yieldOutside;
DC15.BalanceOutsideFit = balanceOutside;
DC15.BalanceNegative = isfinite(BalanceRaw)&BalanceRaw<0;

%% 5. Select one source without overwriting original measurements
% Direct API first, then full-coverage native direct readings, then models.
% A provisional counter zero is lower confidence than a returned delta.
sourceNames = ["Direct API output";"Native direct output";"ChargeController from PVP";"ChargeController from dYU";"Provisional dYU zero";"DC bus balance"];
source = zeros(n,1,'uint8'); selected = nan(n,1);
options = [Direct,Native,InputModel,YieldReturned,YieldProvisional,Balance];
allowed = [true true true true cfg.allowProvisionalYieldZero cfg.allowBalanceFallback];
for j=1:numel(sourceNames)
    if ~allowed(j), continue; end
    k = source==0 & isfinite(options(:,j));
    if j==6
        k = k & ~balanceOutside & ~DC15.BatteryBothDirections;
    end
    selected(k)=options(k,j); source(k)=j;
end
DC15.DCSourceCode = source;
DC15.DCSource = repmat("Unresolved",n,1);
for j = 1:numel(sourceNames)
    DC15.DCSource(source==j) = sourceNames(j);
end
DC15.DCComplete = isfinite(selected);
DC15.DCModelled = source>=3;
DC15.DCProvisionalZero = source==5;
DC15.DCOutsideFit = (source==3&inputOutside)|(source==4&yieldOutside)|(source==5&yieldOutside)|(source==6&balanceOutside);
% Source disagreements are flagged, not treated as proof of which is wrong.
DC15.DirectNativeDifference_W = Direct-Native;
DC15.InputYieldDifference_W = InputModel-YieldReturned;
DC15.DirectInputDifference_W = Direct-InputModel;
DC15.DirectYieldDifference_W = Direct-YieldReturned;
differences = [DC15.DirectNativeDifference_W,DC15.InputYieldDifference_W, ...
    DC15.DirectInputDifference_W,DC15.DirectYieldDifference_W];
DC15.DCDisagreement = any(abs(differences)>cfg.disagreementThreshold_W,2);
DC15.ProvisionalZeroConflict = yieldProvisional & ...
    any([Direct,Native,InputModel]>cfg.disagreementThreshold_W,2);
DC15.DCReview = ~DC15.DCComplete | DC15.DCProvisionalZero | DC15.DCOutsideFit | ...
    DC15.DCDisagreement | DC15.ProvisionalZeroConflict | source==6 | DC15.VRMFirmwareUpdateDay;
% The downstream demand stage uses these names for the selected PV series.
DC15.pv_dc_corrected_W = selected;
DC15.pv_dc_corrected_kWh = selected/4000;
DC15.pv_total_corrected_kWh = DC15.pv_ac_total_kWh + DC15.pv_dc_corrected_kWh;
DC15.PVComplete = DC15.ACComplete & DC15.DCComplete;
DC15.pv_total_corrected_kWh(~DC15.PVComplete)=NaN;
DC15.pv_total_corrected_W = 4000*DC15.pv_total_corrected_kWh;
DC15.Review = DC15.ACReview | DC15.DCReview;

%% 6. Compare routes on the study grid and on the full VRM overlap
% A native reference requires a full quarter of valid controller output.
% Use model-identification dates for both reports. A split can lie entirely
% outside the study year. Its later VRM readings still support a route check.
split = classifyQuarters(Time,M.Time,validationStart,testStart);
DC15.Split = split;
DC15_sim = DC15([],:);
if all(DC15.PVComplete), DC15_sim = DC15; end
[Validation,MatchedValidation,APIComparison] = comparisonReports(split,Native,X,labels);
[found,idx] = ismember(A.Time,Native15.Time);
archiveNative = align(Native15.Power_W,found,idx,height(A));
archiveSplit = classifyQuarters(A.Time,M.Time,validationStart,testStart);
[ArchiveValidation,ArchiveMatchedValidation] = comparisonReports( ...
    archiveSplit,archiveNative,archiveCandidates,labels);

%% 7. Source coverage and energy accounting
allNames = ["Unresolved";sourceNames];
SourceSummary = table();
for j = 0:numel(sourceNames)
    use = source==j;
    row = table(j,allNames(j+1),nnz(use),100*mean(use), ...
        knownSum(DC15.pv_dc_corrected_kWh(use)),nnz(use & DC15.DCReview), ...
        'VariableNames',{'Code','Source','Intervals','Share_pct','KnownDC_kWh','ReviewIntervals'});
    SourceSummary = [SourceSummary;row]; %#ok<AGROW>
end
Summary = table(Time(1),Time(end)+minutes(15),n,nnz(DC15.DCComplete), ...
    nnz(DC15.ACComplete),nnz(DC15.PVComplete),nnz(DC15.Review), ...
    knownSum(DC15.pv_dc_corrected_kWh),knownSum(DC15.pv_total_corrected_kWh), ...
    all(DC15.PVComplete),'VariableNames',{'StartUTC','EndUTCExclusive','Intervals', ...
    'DCComplete','ACComplete','PVComplete','ReviewIntervals','KnownDC_kWh', ...
    'KnownTotalPV_kWh','ReadyNumericPV'});
Daily = periodReport(DC15,'day');
Monthly = periodReport(DC15,'month');
% Retain the original UTC period tables for downstream readers. Use local
% calendar boundaries for the thesis, including the clock-change days.
MonthlyLocal = periodReport(DC15,'month',cfg.localZone);
Unresolved=DC15(~DC15.PVComplete,:);
Review=DC15(DC15.Review,:);
disp(Summary); disp(SourceSummary); disp(MonthlyLocal);
disp(ArchiveValidation(ArchiveValidation.Split=="Test" & ArchiveValidation.Subset=="All",:));
fprintf('Negative balance candidates: %d; selected provisional zeros: %d; unresolved PV: %d.\n',nnz(DC15.BalanceNegative),nnz(DC15.DCProvisionalZero),height(Unresolved));
if ~isempty(Unresolved),warning('PV gaps remain. DC15_sim is empty; investigate Unresolved before simulation.');end
if any(DC15.Review),warning('Review flags remain. Numeric completeness is not physical validation.');end

%% 8. Persist results before plotting
if ~isfolder(out),mkdir(out);end
Metadata=struct('TimeZone','UTC','TimestampConvention','Interval start','IntervalSeconds',900, ...
    'EnergyUnit','kWh','PowerUnit','W','Scope','Retrospective delivered DC PV; curtailment and unconstrained PV availability are not reconstructed.', ...
    'Selection','Direct API, full native direct, PVP model, returned dYU model, flagged provisional zero, optional balance.', ...
    'Balance','Battery terminal DC power minus effective MultiPlus DC output; external DC auxiliaries already included.', ...
    'Validation','Shared device telemetry; previously reviewed time splits; not independent meters.', ...
    'SourceFiles',{{vrmFile,acFile,ccFile,mpFile}});
Metadata.VRMRunID = vrmRunID;
Metadata.LocalZone = cfg.localZone;
Metadata.ArchiveValidationScope = 'API15 versus complete native quarters within the fitted chronological splits.';
Metadata.StudyPeriodSource = 'ACPV15.Time from AC_PV_synchronization';
testStartUTC = max([testStart;M.Time(1);A.Time(1)]);
testEndUTC = min(M.Time(end),A.Time(end)+minutes(15));
[ThesisMetrics,studySharePct] = thesisReport(DC15,SourceSummary,ArchiveValidation, ...
    testStartUTC,testEndUTC,cfg);
matFile = fullfile(out,'DC_PV_corrected.mat');
tempMAT = [tempname(out) '.mat'];
try
    save(tempMAT,'DC15','DC15_sim','Native15','Summary','SourceSummary', ...
        'Validation','MatchedValidation','APIComparison','Daily','Monthly','MonthlyLocal', ...
        'ArchiveValidation','ArchiveMatchedValidation','ThesisMetrics','Unresolved','Review','Metadata','cfg','-v7.3');
    [ok,message] = movefile(tempMAT,matFile,'f');
    assert(ok,'Could not publish %s: %s',matFile,message);
catch problem
    removeTemp(tempMAT);
    rethrow(problem);
end
if cfg.writeCSV
    reports = {DC15,Summary,SourceSummary,Validation,MatchedValidation,APIComparison, ...
        Daily,Monthly,MonthlyLocal,ArchiveValidation,ArchiveMatchedValidation,Unresolved,Review};
    names = ["DC15","Summary","SourceSummary","Validation","MatchedValidation","APIComparison", ...
        "Daily","Monthly","MonthlyLocal","ArchiveValidation","ArchiveMatchedValidation","Unresolved","Review"];
    for j = 1:numel(names)
        writetable(reports{j},fullfile(out,names(j)+".csv"));
    end
end
if cfg.writeThesisResults
    publishResults(ThesisMetrics,fullfile(project,cfg.thesisResultsFolder));
end

%% 9. Study-period figures and diagnostics
if cfg.makePlots
    plotTime = Time; plotTime.TimeZone = cfg.localZone;
    plotStudyGeneration(plotTime,DC15.pv_dc_corrected_kWh,studySharePct,MonthlyLocal,out,cfg);
    f = stageFigure('DC PV reconstruction and coverage',15); tiledlayout(3,1,'TileSpacing','compact');
    nexttile; plot(plotTime,DC15.pv_dc_corrected_W/1000); grid on; ylabel('DC PV [kW]'); title('Selected DC bus generation');
    nexttile; plot(plotTime,[DC15.pv_ac_total_kWh,DC15.pv_dc_corrected_kWh,DC15.pv_total_corrected_kWh]*4); grid on; ylabel('PV [kW]'); legend('AC PV','DC PV','Total PV','Location','best');
    nexttile; stairs(plotTime,double(source)); grid on; yticks(0:6); yticklabels(["Unresolved";sourceNames]); ylim([-.3 6.3]); title('Selected source');
    saveFigure(f,out,'DC_PV_sources',cfg);
    f = stageFigure('DC PV cross-source validation - native test period',13); tiledlayout(2,2,'TileSpacing','compact');
    for j=[1 2 4 5]
        nexttile; k=archiveSplit=="Test" & isfinite(archiveNative) & isfinite(archiveCandidates(:,j));
        scatter(archiveNative(k),archiveCandidates(k,j),5,'.'); hold on;
        if any(k)
            limits = [min([archiveNative(k);archiveCandidates(k,j);0]), ...
                      max([archiveNative(k);archiveCandidates(k,j);1])];
            plot(limits,limits,'k--');
        else
            text(.5,.5,'No matched test intervals','Units','normalized','HorizontalAlignment','center');
        end
        grid on; xlabel('Native direct output [W]'); ylabel('Candidate [W]'); title(labels(j));
    end
    saveFigure(f,out,'DC_PV_validation',cfg);
    f = stageFigure('DC PV monthly energy and coverage',10); tiledlayout(2,1,'TileSpacing','compact');
    nexttile; bar(MonthlyLocal.PeriodStartLocal,[MonthlyLocal.KnownAC_kWh,MonthlyLocal.KnownDC_kWh],'stacked'); grid on; ylabel('Known energy [kWh]'); legend('AC-coupled PV','DC-coupled PV','Location','northwest');
    nexttile; plot(MonthlyLocal.PeriodStartLocal,[MonthlyLocal.DCCoverage_pct,MonthlyLocal.PVCoverage_pct],'-o'); grid on; ylim([0 105]); ylabel('Calendar coverage [%]'); legend('DC PV','Total PV','Location','best');
    saveFigure(f,out,'DC_PV_monthly',cfg);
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
function checkQuarterGrid(t)
    assert(~isempty(t) && all(seconds(diff(t))==900) && ...
        all(mod(round(posixtime(t)*1000),900000)==0),'Expected a continuous UTC 15-minute grid.');
end
function x = align(v,ok,ix,n)
    x = nan(n,1);
    x(ok) = double(v(ix(ok)));
end
function x = alignOptionalFlag(T,field,ok,ix,n)
    x = false(n,1);
    if ismember(field,T.Properties.VariableNames)
        v = T.(field);
        x(ok) = logical(v(ix(ok)));
    end
end
function x = validGeneration(x)
    x = double(x(:));
    x(~isfinite(x) | x<0) = NaN;
end
function Q = aggregateNative(t,p,step)
    % Integrate each valid pair as a straight line. An accepted segment is at
    % most one quarter-hour long, so it can cross only one internal boundary.
    s = posixtime(t);
    base = floor(s(1)/900)*900;
    n = floor((s(end)-base)/900)+1;
    spacing = diff(s);
    valid = isfinite(p) & p>=0;
    i = find(spacing>=step(1) & spacing<=step(2) & valid(1:end-1) & valid(2:end));
    bin = floor((s(i)-base)/900)+1;
    duration = spacing(i);
    first = min(s(i+1),base+bin*900)-s(i);
    second = duration-first;
    midPower = p(i)+(p(i+1)-p(i)).*first./duration;
    crosses = second>0;
    bins = [bin;bin(crosses)+1];
    Coverage_s = accumarray(bins,[first;second(crosses)],[n 1]);
    secondEnergy = second.*(midPower+p(i+1))/2;
    energy_Ws = accumarray(bins,[first.*(p(i)+midPower)/2;secondEnergy(crosses)],[n 1]);
    Power_W = energy_Ws/900;
    Power_W(abs(Coverage_s-900)>1e-4) = NaN;
    Time = datetime(base+(0:n-1)'*900,'ConvertFrom','posixtime','TimeZone','UTC');
    Q = table(Time,Coverage_s,Power_W);
end
function id = checkRunIDs(V,C,B)
    stages = {V,C,B};
    ids = strings(1,3);
    for j = 1:3
        if isfield(stages{j},'Metadata') && isfield(stages{j}.Metadata,'VRMRunID')
            ids(j) = string(stages{j}.Metadata.VRMRunID);
        end
    end
    available = ids~="";
    assert(numel(unique(ids(available)))<=1, ...
        'VRM run IDs differ. Refit the charge controller and MultiPlus on the selected VRM MAT.');
    if any(~available)
        warning('A stage MAT lacks VRMRunID. Its provenance could not be checked.');
    end
    id = ids(1);
end
function split = classifyQuarters(t,native,valStart,testStart)
    finish = t+minutes(15);
    inside = t>=native(1) & finish<=native(end);
    split = repmat("Outside native period",size(t));
    split(inside & finish<=valStart) = "Train";
    split(inside & t>=valStart & finish<=testStart) = "Validation";
    split(inside & t>=testStart) = "Test";
    split(inside & ((t<valStart & finish>valStart) | (t<testStart & finish>testStart))) = "Crosses split";
end
function [available,matched,api] = comparisonReports(split,native,X,labels)
    available = table(); matched = table(); api = table();
    commonRoutes = [1 2 4 5];
    for s = ["Train","Validation","Test"]
        for subset = ["All","Active native (>50 W)"]
            mask = split==s & isfinite(native);
            if subset~="All", mask = mask & native>50; end
            common = mask & all(isfinite(X(:,commonRoutes)),2);
            for j = 1:numel(labels)
                available = [available;metric(s,subset,labels(j),native,X(:,j),mask)]; %#ok<AGROW>
            end
            for j = commonRoutes
                matched = [matched;metric(s,subset,labels(j),native,X(:,j),common)]; %#ok<AGROW>
            end
        end
        if nargout>2
            mask = split==s & all(isfinite(X(:,[1 2 4])),2);
            api = [api;metric(s,"Matched API","PVP model",X(:,1),X(:,2),mask); ...
                metric(s,"Matched API","dYU model",X(:,1),X(:,4),mask)]; %#ok<AGROW>
        end
    end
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
function R = periodReport(T,period,zone)
    if nargin<3, zone = 'UTC'; end
    local = T.Time;
    local.TimeZone = zone;
    [starts,~,group] = unique(dateshift(local,'start',period));
    R = table();
    for j=1:numel(starts)
        begin = starts(j);
        if strcmp(period,'day'), finish = begin+caldays(1); else, finish = begin+calmonths(1); end
        use = group==j;
        expected = seconds(finish-begin)/900;
        dc = nnz(use & T.DCComplete);
        pv = nnz(use & T.PVComplete);
        acEnergy = knownSum(T.pv_ac_total_kWh(use & T.ACComplete));
        dcEnergy = knownSum(T.pv_dc_corrected_kWh(use));
        total = knownSum(T.pv_total_corrected_kWh(use));
        full = NaN;
        if pv==expected, full = total; end
        beginUTC = begin; finishUTC = finish;
        beginUTC.TimeZone = 'UTC'; finishUTC.TimeZone = 'UTC';
        row = table(beginUTC,finishUTC,expected,nnz(use),dc,pv,100*dc/expected,100*pv/expected, ...
            acEnergy,dcEnergy,total,full,nnz(use & T.DCProvisionalZero),nnz(use & T.Review), ...
            'VariableNames',{'PeriodStartUTC','PeriodEndUTCExclusive','ExpectedIntervals','GridIntervals', ...
            'DCIntervals','PVIntervals','DCCoverage_pct','PVCoverage_pct','KnownAC_kWh','KnownDC_kWh', ...
            'KnownTotalPV_kWh','CompletePeriodPV_kWh','ProvisionalZeroIntervals','ReviewIntervals'});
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
function plotStudyGeneration(time,dc_kWh,shares,monthly,out,cfg)
    names = ["AC-coupled PV";"DC-coupled PV"];
    colours = [cfg.acColour;cfg.dcColour];

    fig = stageFigure('DC-coupled PV energy',7.5);
    ax = axes('Parent',fig);
    plot(ax,time,dc_kWh,'.-','Color',cfg.dcColour,'MarkerSize',2,'LineWidth',0.6);
    xlim(ax,[time(1),time(end)+minutes(15)]);
    if time(end)-time(1)>=days(90), xtickformat(ax,'MMM yyyy'); end
    ylabel(ax,'Energy per quarter-hour [kWh]');
    grid(ax,'on');
    saveFigure(fig,out,'DC_PV_quarter_hour_energy',cfg);

    fig = stageFigure('Shares of delivered PV energy',8);
    fig.Position(3) = 12.5;
    layout = tiledlayout(fig,1,1,'Padding','compact');
    ax = nexttile(layout);
    if all(isfinite(shares))
        present = shares>0;
        objects = pie(ax,shares(present),repmat({''},nnz(present),1));
        keys = gobjects(2,1);
        keys(present) = objects(isgraphics(objects,'patch'));
        hold(ax,'on');
        for j = 1:2
            if ~present(j), keys(j) = patch(ax,NaN,NaN,colours(j,:)); end
            set(keys(j),'FaceColor',colours(j,:),'EdgeColor','white');
        end
        axis(ax,'equal');
        lg = legend(ax,keys,compose('%s  %.2f%%',names,shares), ...
            'Orientation','horizontal','Box','off');
        lg.Layout.Tile = 'south';
    else
        axis(ax,'off');
        text(ax,0.5,0.5,'Shares require complete coverage and positive total PV energy.', ...
            'Units','normalized','HorizontalAlignment','center');
    end
    saveFigure(fig,out,'PV_generation_shares',cfg);

    fig = stageFigure('Monthly delivered PV energy',8.5);
    layout = tiledlayout(fig,1,1,'Padding','compact');
    ax = nexttile(layout);
    n = height(monthly);
    months = (1:n)';
    % GridIntervals counts just the portion of a local month in the study.
    % If any of those quarters lacks either source, the full stack is unknown.
    complete = monthly.PVIntervals==monthly.GridIntervals;
    energy_MWh = [monthly.KnownAC_kWh,monthly.KnownDC_kWh]/1000;
    energy_MWh(~complete,:) = NaN;
    positions = months;
    if n==1  % bar interprets a one-row input as a single vector series.
        positions = [1;2];
        energy_MWh(2,:) = NaN;
    end
    bars = bar(ax,positions,energy_MWh,0.74,'stacked','EdgeColor','none');
    for j = 1:2
        bars(j).FaceColor = colours(j,:);
        bars(j).DisplayName = char(names(j));
    end
    hold(ax,'on');
    if any(~complete)
        plot(ax,months(~complete),zeros(nnz(~complete),1),'kx','LineWidth',1.3, ...
            'MarkerSize',7,'DisplayName','Incomplete coverage','Clipping','off');
    end
    shown = 1:ceil(n/12):n;
    xlim(ax,[0.5 n+0.5]); xticks(ax,months(shown));
    xticklabels(ax,string(monthly.PeriodStartLocal(shown),'MMM yyyy','en_US'));
    xtickangle(ax,35); ylabel(ax,'Monthly PV energy [MWh]');
    grid(ax,'on'); ax.XGrid = 'off';
    lg = legend(ax,'show');
    lg.Orientation = 'horizontal'; lg.Box = 'off'; lg.Layout.Tile = 'north';
    saveFigure(fig,out,'PV_generation_monthly_stacked',cfg);
end
function saveFigure(f,out,name,cfg)
    if cfg.savePlots
        savefig(f,fullfile(out,[name '.fig']));
        exportgraphics(f,fullfile(out,[name '.png']),'Resolution',300);
    end
end
function [T,studySharePct] = thesisReport(D,sources,archive,checkStart,checkEnd,cfg)
    T = table('Size',[0 8],'VariableTypes', ...
        {'string','double','string','string','string','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context','PeriodStartUTC', ...
        'PeriodEndUTCExclusive','GeneratedUTC'});
    generated = stampUTC(datetime('now','TimeZone','UTC'));
    begin = stampUTC(checkStart);
    finish = stampUTC(max(checkStart,checkEnd));
    check = archive(archive.Split=="Test" & archive.Subset=="All" & ...
        archive.Method=="dYU model (returned)",:);
    add("TestYieldPairs",check.Intervals,"quarters","%d","Returned yield and complete native output in the test overlap");
    add("TestYieldMAEW",check.MAE_W,"W","%.2f","MAE of output from returned yield against native mean output");

    begin = stampUTC(D.Time(1));
    finish = stampUTC(D.Time(end)+minutes(15));
    add("ExpectedQuarters",height(D),"quarters","%d","Synchronized study grid");
    add("DCCompleteQuarters",nnz(D.DCComplete),"quarters","%d","Available DC bus output");
    add("PVCompleteQuarters",nnz(D.PVComplete),"quarters","%d","Both AC and DC generation available");
    add("PVCompletePct",100*mean(D.PVComplete),"percent","%.2f","Share of study quarters with both AC and DC");
    add("PVComplete",double(all(D.PVComplete)),"flag","%d","Complete AC and DC energy in every study interval");
    add("NativeMinStepSeconds",cfg.nativeStep_s(1),"s","%g","Minimum accepted native step");
    add("NativeMaxStepSeconds",cfg.nativeStep_s(2),"s","%g","Maximum accepted native step");
    add("AllowProvisionalZero",double(cfg.allowProvisionalYieldZero),"flag","%d","Provisional zero eligible for selection");
    add("AllowBalanceFallback",double(cfg.allowBalanceFallback),"flag","%d","DC bus balance eligible for selection");
    add("DCReviewQuarters",nnz(D.DCReview),"quarters","%d","Review flags on DC reconstruction");
    add("KnownDCKWh",knownSum(D.pv_dc_corrected_kWh),"kWh","%.2f","Sum over resolved DC intervals");
    add("KnownTotalPVKWh",knownSum(D.pv_total_corrected_kWh),"kWh","%.2f","AC plus DC on joint complete intervals");
    % A study-period total requires complete coverage of the relevant series.
    ac = NaN; dc = NaN; total = NaN;
    if all(D.ACComplete), ac = sum(D.pv_ac_total_kWh)/1000; end
    if all(D.DCComplete), dc = sum(D.pv_dc_corrected_kWh)/1000; end
    if all(D.PVComplete), total = sum(D.pv_total_corrected_kWh)/1000; end
    add("StudyACMWh",ac,"MWh","%.2f","AC generation over the complete study period");
    add("StudyDCMWh",dc,"MWh","%.2f","DC bus generation over the complete study period");
    add("StudyTotalPVMWh",total,"MWh","%.2f","Combined delivered generation over the complete study period");
    studySharePct = [NaN;NaN];
    if isfinite(total) && total>0
        studySharePct = 100*[ac;dc]/total;
    end
    add("StudySharesAvailable",double(all(isfinite(studySharePct))),"flag","%d","Complete coverage and positive total delivered generation");
    add("StudyACSharePct",studySharePct(1),"percent","%.2f","AC share of total delivered study period PV energy");
    add("StudyDCSharePct",studySharePct(2),"percent","%.2f","DC bus share of total delivered study period PV energy");
    tags = ["Unresolved","DirectAPI","NativeDirect","InputModel","YieldModel","ProvisionalZero","Balance"];
    assert(isequal(sources.Code,(0:numel(tags)-1)') && sum(sources.Intervals)==height(D), ...
        'Source counts do not account for the study grid.');
    for j = 1:numel(tags)
        add(tags(j)+"Quarters",sources.Intervals(j),"quarters","%d",sources.Source(j));
        add(tags(j)+"Pct",sources.Share_pct(j),"percent","%.2f",sources.Source(j));
    end

    function add(key,value,unit,fmt,context)
        display = "NA";
        if isfinite(value), display = string(sprintf(fmt,value)); end
        T(end+1,:) = {key,value,unit,display,context,begin,finish,generated};
    end
end
function s = stampUTC(t)
    t.TimeZone = 'UTC';
    t.Format = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    s = string(t);
end
function publishResults(T,folder)
    if ~isfolder(folder), mkdir(folder); end
    dest = fullfile(folder,'DC_PV_reconstruction.csv');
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
