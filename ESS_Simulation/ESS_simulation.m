%% Producer energy storage system simulation and historical comparison
% Purpose      Replay the producer installation on the reconstructed PV and
%              household demand profiles and compare grid exchange and battery
%              state of charge with the corresponding measurements.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (revision)
%
% Run          Place beside ESS_model.m in ESS_Simulation and run the complete
%              script after load reconstruction and component identification.
%              Section 1 controls the replay period, operating limits and exports.
% Input        Load_Reconstruction/load_results/Load_reconstructed.mat provides
%              Load15_sim with PV generation, household demand and meter readings.
%              VRM_Preprocessing/api_results/VRM_API_preprocessed.mat provides
%              API15 with reported SoC and the minimum SoC setting where available.
%              MultiPlus_model_parameters.mat and Battery_model_parameters.mat
%              provide SelectedModel for their respective component functions.
% Output       ess_results/ESS_simulation_results.mat contains ESS15 for the
%              community simulations. ESS_monthly_grid_replay.png compares
%              measured and simulated monthly grid import and export.
%              thesis_results/ESS_simulation.csv supplies the Chapter 4
%              values (LaTeX dataset name ESS) for a complete study year.
% Conventions  Quarter-hours start in UTC. Power is the interval mean in W and
%              energy is in kWh. Positive grid exchange denotes import. Monthly
%              totals follow Austrian local time. SoC errors are in percentage points.
% Quality      Check stage provenance, interval coverage and energy conservation.
%              Compare net grid flows at the same quarter-hour resolution. The
%              external grid meter also contributes to reconstructed demand.
% API manual   https://vrm-api-docs.victronenergy.com/
% AI support   AI tools assisted with restructuring the replay, documenting the
%              measurement comparison and implementing the thesis results export.
clearvars; clc; close all;

%% 1. Set the study period and replay assumptions
cfg.selectProjectFolder = false;
cfg.localZone = 'Europe/Vienna';
studyStartLocal = datetime(2025,10,1,'TimeZone',cfg.localZone);
cfg.annualStartUTC = studyStartLocal;
cfg.annualEndUTCExclusive = studyStartLocal + calyears(1);
cfg.annualStartUTC.TimeZone = 'UTC';
cfg.annualEndUTCExclusive.TimeZone = 'UTC';
cfg.startUTC = cfg.annualStartUTC;               % inclusive
cfg.endUTCExclusive = cfg.annualEndUTCExclusive; % exclusive
cfg.initialSOC_pct = NaN;       % first VRM interval mean approximates initial SoC
cfg.fallbackInitialSOC_pct = 50;
% Empty overrides inherit the fitted battery file's capacity and operating limits.
cfg.capacity_kWh = [];
cfg.socMin_pct = [];
cfg.socMax_pct = [];
cfg.batteryChargeMax_W = [];
cfg.batteryDischargeMax_W = [];
cfg.multiACChargeMax_W = 12000;       % assumed aggregate net conversion limits
cfg.multiACDischargeMax_W = 12000;
cfg.runNoBattery = false;             % additional run with the converter energised
cfg.writeCSV = true;                  % diagnostic tables
cfg.writeThesisResults = true;        % independent of diagnostic CSVs and plots
cfg.makePlots = true;
cfg.savePlots = true;
cfg.plotStartUTC = datetime(2026,6,1,'TimeZone','UTC');
cfg.plotDays = 7;

%% 2. Load the producer profiles, component parameters and historical references
root = fileparts(mfilename('fullpath'));
assert(~isempty(root),'Save this script in ESS_Simulation first.');
project = fileparts(root);
if cfg.selectProjectFolder
    project = uigetdir(project,'Select the V6 project folder');
    if isequal(project,0), return; end
end
mpDir = fullfile(project,'MultiPlus_Modelling');
batDir = fullfile(project,'Battery_Modelling');
loadFile = fullfile(project,'Load_Reconstruction','load_results','Load_reconstructed.mat');
vrmFile = fullfile(project,'VRM_Preprocessing','api_results','VRM_API_preprocessed.mat');
mpFile = fullfile(mpDir,'multiplus_results','MultiPlus_model_parameters.mat');
batFile = fullfile(batDir,'battery_results','Battery_model_parameters.mat');
required = {loadFile,vrmFile,mpFile,batFile,fullfile(mpDir,'MultiPlus_model.m'), ...
    fullfile(batDir,'Battery_model.m'),fullfile(root,'ESS_model.m')};
for j = 1:numel(required)
    assert(isfile(required{j}),'Missing V6 stage file: %s',required{j});
end
addpath(root,mpDir,batDir);
S = load(loadFile,'Load15_sim','Metadata');
V = load(vrmFile,'API15','Metadata');
M = load(mpFile,'SelectedModel','Metadata');
B = load(batFile,'SelectedModel','Metadata');
assert(isfield(S,'Load15_sim') && ~isempty(S.Load15_sim), ...
    'Load15_sim is empty or absent. Check the coverage report from Load_reconstruction.m.');
vrmRunID = checkRunIDs({S,V,M,B});
T = S.Load15_sim; A = V.API15; multi = M.SelectedModel; battery = B.SelectedModel;
clear S V M B
assert(isfield(multi,'IncludesExternalDCAuxiliary') && multi.IncludesExternalDCAuxiliary, ...
    'The producer replay requires the effective DC-bus MultiPlus model.');
required = {'Time','pv_ac_in_kWh','pv_ac_out_kWh','pv_dc_corrected_kWh','load_kWh', ...
    'grid_meter_import_kWh','grid_meter_export_kWh','BatteryChargeCounter_kWh', ...
    'BatteryDischargeCounter_kWh','BatteryCounterProvisional','MultiPlusMeasuredAC_W', ...
    'BatteryMeasuredDC_W','LoadSourceCode','LoadReview','PVReview','SimulationComplete'};
assert(all(ismember(required,T.Properties.VariableNames)),'Load15_sim schema mismatch.');
assert(all(ismember({'Time','bat_soc_pct'},A.Properties.VariableNames)), ...
    'Expected the battery SoC channel in the V6 API15 table.');
assert(~isempty(T.Time.TimeZone) && ~isempty(A.Time.TimeZone),'Time zone missing.');
T.Time.TimeZone = 'UTC'; A.Time.TimeZone = 'UTC';
assert(all(seconds(diff(T.Time))==900) && all(mod(posixtime(T.Time),900)==0), ...
    'Load15_sim must contain consecutive UTC quarter-hours.');
assert(all(seconds(diff(A.Time))>0) && all(mod(posixtime(A.Time),900)==0), ...
    'VRM reference timestamps must be unique UTC quarter-hour starts.');
if isnat(cfg.startUTC), cfg.startUTC=T.Time(1); end
if isnat(cfg.endUTCExclusive), cfg.endUTCExclusive=T.Time(end)+minutes(15); end
assert(cfg.startUTC<cfg.endUTCExclusive && mod(posixtime(cfg.startUTC),900)==0 && ...
    mod(posixtime(cfg.endUTCExclusive),900)==0,'Invalid replay boundaries.');
T = T(T.Time>=cfg.startUTC & T.Time<cfg.endUTCExclusive,:);
assert(height(T)==seconds(cfg.endUTCExclusive-cfg.startUTC)/900 && ...
    all(T.SimulationComplete),'Load15_sim does not cover the complete requested replay.');
meter = T{:,{'grid_meter_import_kWh','grid_meter_export_kWh'}};
assert(all(isfinite(meter(:)) & meter(:)>=0),'Invalid external grid-meter energy.');
[matched,idx] = ismember(T.Time,A.Time);
refSOC = nan(height(T),1); refSOC(matched) = A.bat_soc_pct(idx(matched));
refSOC(~isfinite(refSOC) | refSOC<0 | refSOC>100) = NaN;
minSOCSetting = nan(height(T),1);
if ismember('ess_min_soc_pct',A.Properties.VariableNames)
    minSOCSetting(matched) = A.ess_min_soc_pct(idx(matched));
    minSOCSetting(minSOCSetting<0 | minSOCSetting>100) = NaN;
end
clear A
initialFromVRM = isnan(cfg.initialSOC_pct) && isfinite(refSOC(1));
if initialFromVRM
    cfg.initialSOC_pct = refSOC(1);
    initialSource = "First VRM interval mean";
elseif isnan(cfg.initialSOC_pct)
    cfg.initialSOC_pct = cfg.fallbackInitialSOC_pct;
    initialSource = "Configured fallback";
    warning('First VRM SoC unavailable. Starting from the configured fallback.');
else
    initialSource = "Configured initial SoC";
end
cfgFields = {'capacity_kWh','socMin_pct','socMax_pct','batteryChargeMax_W','batteryDischargeMax_W'};
modelFields = {'Capacity_kWh','SOCMin_pct','SOCMax_pct','ChargePowerMax_W','DischargePowerMax_W'};
for j = 1:numel(cfgFields)
    if isempty(cfg.(cfgFields{j}))
        cfg.(cfgFields{j}) = battery.(modelFields{j});
    else
        battery.(modelFields{j}) = cfg.(cfgFields{j});
    end
end
fprintf('Replay: %s to %s UTC (exclusive), %d quarter-hours.\n', ...
    string(cfg.startUTC),string(cfg.endUTCExclusive),height(T));
fprintf('Initial SoC %.2f%% (%s); fixed reserve %.2f%%.\n', ...
    cfg.initialSOC_pct,initialSource,cfg.socMin_pct);

%% 3. Check dispatch and replay the installed system continuously
ModelChecks = checkModel(battery,multi,cfg);
assert(all(ModelChecks.Passed),'ESS dispatch check failed.');
% Only these columns enter the model. The reference series are attached afterwards.
drivingFields = {'Time','pv_ac_in_kWh','pv_ac_out_kWh','pv_dc_corrected_kWh','load_kWh'};
inputs = T(:,drivingFields);
ESS15 = ESS_model(inputs,battery,multi,cfg);
ESS15.grid_meter_import_kWh = T.grid_meter_import_kWh;
ESS15.grid_meter_export_kWh = T.grid_meter_export_kWh;
ESS15.grid_meter_net_kWh = T.grid_meter_import_kWh-T.grid_meter_export_kWh;
ESS15.battery_counter_charge_kWh = T.BatteryChargeCounter_kWh;
ESS15.battery_counter_discharge_kWh = T.BatteryDischargeCounter_kWh;
ESS15.battery_counter_provisional = T.BatteryCounterProvisional;
ESS15.multi_measured_ac_W = T.MultiPlusMeasuredAC_W;
ESS15.battery_measured_dc_W = T.BatteryMeasuredDC_W;
ESS15.soc_reference_pct = refSOC;
ESS15.soc_reserve_setting_pct = minSOCSetting;
ESS15.LoadSourceCode = T.LoadSourceCode;
ESS15.LoadReview = T.LoadReview; ESS15.PVReview = T.PVReview;
ESS15.grid_error_W = 4000*(ESS15.grid_net_kWh-ESS15.grid_meter_net_kWh);
ESS15.soc_error_pp = ESS15.soc_mean_pct-refSOC;
% The first mean SoC is no longer an evaluation target if used to initialise.
if initialFromVRM, ESS15.soc_error_pp(1) = NaN; end
basis = T.LoadSourceCode;
if ismember('LoadBasisCode',T.Properties.VariableNames), basis=T.LoadBasisCode; end
ESS15.Split = repmat("Other demand source",height(T),1);
ESS15.Split(ismember(basis,[1 2])) = "Measured AC period";
ESS15.Split(ismember(basis,[3 4])) = "Direct VRM demand";
ESS15.Split(basis==6) = "Historical counter period";

%% 4. Compare matched intervals and keep study-year results distinct
Summary = energySummary(ESS15,"Full baseline");
MeasuredComparison = referenceComparison(ESS15,"Full baseline");
annual = ESS15.Time>=cfg.annualStartUTC & ESS15.Time<cfg.annualEndUTCExclusive;
fullStudy = nnz(annual)==seconds(cfg.annualEndUTCExclusive-cfg.annualStartUTC)/900;
AnnualSummary = Summary([],:);
AnnualComparison = MeasuredComparison([],:);
AnnualMetrics = table();
AnnualMonthly = table();
ThesisMetrics = table();
if fullStudy
    study = ESS15(annual,:);
    AnnualSummary = energySummary(study,"Annual baseline");
    AnnualComparison = referenceComparison(study,"Annual baseline");
    AnnualMetrics = [metricsRow("Net grid power",study.grid_error_W,"W"); ...
        metricsRow("Battery state of charge",study.soc_error_pp,"pp"); ...
        metricsRow("Battery terminal power",study.battery_W-study.battery_measured_dc_W,"W"); ...
        metricsRow("MultiPlus net AC power",study.multi_ac_W-study.multi_measured_ac_W,"W")];
    AnnualMonthly = periodSummary(study,'month',cfg.localZone);
    ThesisMetrics = thesisReport(study,AnnualSummary,AnnualComparison,AnnualMetrics,cfg,initialSource);
end
GridValidation = table(); SOCValidation = table();
for name = ["All","Measured AC period","Historical counter period","Direct VRM demand","Other demand source"]
    use = true(height(ESS15),1);
    if name~="All", use=ESS15.Split==name; end
    GridValidation = [GridValidation;metricsRow(name,ESS15.grid_error_W(use),"W")]; %#ok<AGROW>
    SOCValidation = [SOCValidation;metricsRow(name,ESS15.soc_error_pp(use),"pp")]; %#ok<AGROW>
end
Daily = periodSummary(ESS15,'day',cfg.localZone);
Monthly = periodSummary(ESS15,'month',cfg.localZone);
Quality = table(height(ESS15),nnz(ESS15.LoadReview),nnz(ESS15.PVReview), ...
    nnz(ESS15.MultiPlusOutsideFit),nnz(ESS15.BatteryLimited), ...
    nnz(ESS15.MultiPlusLimited),nnz(ESS15.DCPVCurtailed), ...
    max(abs(ESS15.SystemResidual_kWh)),sum(ESS15.SystemResidual_kWh), ...
    'VariableNames',{'Intervals','LoadReview','PVReview','MultiPlusOutsideFit', ...
    'BatteryLimited','MultiPlusLimited','DCPVCurtailed','MaxBalanceError_kWh','NetBalanceError_kWh'});
disp(AnnualComparison); disp(AnnualMetrics); disp(Quality);

%% 5. Optional comparison without usable battery capacity
NoBattery15 = ESS15([],:); ScenarioSummary = Summary;
if cfg.runNoBattery
    noBattery = battery; noBattery.Capacity_kWh = 0;
    NoBattery15 = ESS_model(inputs,noBattery,multi,cfg);
    ScenarioSummary = [Summary;energySummary(NoBattery15,"No battery; converter energised")];
end

%% 6. Publish the stage MAT, diagnostics and LaTeX values before plotting
out = fullfile(project,'ESS_Simulation','ess_results');
if ~fullStudy
    % A short trial must not replace the baseline used for community scenarios.
    startTag = string(cfg.startUTC,'yyyyMMdd_HHmm');
    endTag = string(cfg.endUTCExclusive,'yyyyMMdd_HHmm');
    out = fullfile(out,'periods',startTag+"_"+endTag);
    fprintf('Partial replay: diagnostics in %s. Annual thesis export requires the full study year.\n',out);
end
if ~isfolder(out), mkdir(out); end
Metadata = struct('TimeZone','UTC','TimestampConvention','Interval start', ...
    'IntervalSeconds',900,'InitialSOCSource',initialSource,'VRMRunID',vrmRunID, ...
    'Reference','Khatib and Elmenreich (2016), Modeling of Photovoltaic Systems Using MATLAB, chapters 4 and 6.', ...
    'Dispatch','Self-consumption dispatch targeting zero net grid power.', ...
    'Assumptions','Fixed AC demand; aggregate three-phase conversion; reconstructed DC PV at the bus.', ...
    'Validation','Historical agreement: the external meter and other telemetry also contribute to reconstructed demand.', ...
    'GridGross','Registers can contain both directions in a quarter; comparable flows split the signed interval balance.', ...
    'SOCReference','Mean of predicted endpoints versus interval mean; omit the first error if that mean initialised the state.', ...
    'Limits','Fixed reserve; net AC conversion limits, not pass-through current limits.', ...
    'Curtailment','Only additional curtailment relative to reconstructed DC output is observable.');
tmpMAT = [tempname(char(out)) '.mat'];
try
    save(tmpMAT,'ESS15','Summary','AnnualSummary','MeasuredComparison','AnnualComparison', ...
        'AnnualMetrics','AnnualMonthly','ThesisMetrics','GridValidation','SOCValidation', ...
        'Quality','Daily','Monthly','ModelChecks','NoBattery15','ScenarioSummary','battery','multi','cfg','Metadata','-v7.3');
    movefile(tmpMAT,fullfile(out,'ESS_simulation_results.mat'),'f');
catch err
    if isfile(tmpMAT), delete(tmpMAT); end
    rethrow(err);
end
if fullStudy && cfg.writeThesisResults
    thesisFolder = fullfile(project,'thesis_results');
    if ~isfolder(thesisFolder), mkdir(thesisFolder); end
    writeReport(ThesisMetrics,fullfile(thesisFolder,'ESS_simulation.csv'));
end
if cfg.writeCSV
    reports = {ESS15,Summary,AnnualSummary,MeasuredComparison,AnnualComparison, ...
        GridValidation,SOCValidation,Quality,Daily,Monthly,ModelChecks,ScenarioSummary};
    names = ["ESS15","Summary","AnnualSummary","MeasuredComparison","AnnualComparison", ...
        "GridValidation","SOCValidation","Quality","Daily","Monthly","ModelChecks","ScenarioSummary"];
    if fullStudy
        reports = [reports,{AnnualMetrics,AnnualMonthly}];
        names = [names,"AnnualMetrics","AnnualMonthly"];
    end
    if cfg.runNoBattery
        reports{end+1} = NoBattery15; names(end+1) = "NoBattery15";
    end
    for j = 1:numel(names)
        writeReport(reports{j},fullfile(out,names(j)+".csv"));
    end
end
fprintf('ESS results saved in %s\n',out);

%% 7. Plot the monthly comparison and diagnostic time series
if cfg.makePlots
    if fullStudy
        plotMonthly(AnnualMonthly,out,cfg,true);
    end
    plotMonthly(Monthly,out,cfg,false);
    h = stageFigure('Producer daily energy and losses',15);
    tiledlayout(h,3,1,'TileSpacing','compact','Padding','compact');
    ax = nexttile; plot(ax,Daily.PeriodStartLocal,[Daily.PV_kWh,Daily.Load_kWh]);
    ylabel(ax,'Energy [kWh]'); grid(ax,'on'); legend(ax,{'PV at buses','Demand'},'Location','best');
    ax = nexttile; plot(ax,Daily.PeriodStartLocal,[Daily.BatteryCharge_kWh,Daily.BatteryDischarge_kWh]);
    ylabel(ax,'Energy [kWh]'); grid(ax,'on'); legend(ax,{'Battery charge','Battery discharge'},'Location','best');
    ax = nexttile; plot(ax,Daily.PeriodStartLocal,[Daily.MultiPlusLoss_kWh,Daily.BatteryLoss_kWh,Daily.Curtailed_kWh]);
    ylabel(ax,'Energy [kWh]'); grid(ax,'on'); legend(ax,{'Converter and auxiliaries','Battery loss','DC PV curtailed'},'Location','best');
    savePlot(h,out,'ESS_daily_energy',cfg.savePlots);

    z = ESS15.Time>=cfg.plotStartUTC & ESS15.Time<cfg.plotStartUTC+days(cfg.plotDays);
    if ~any(z), z=ESS15.Time<ESS15.Time(1)+days(cfg.plotDays); end
    t = ESS15.Time(z); t.TimeZone = cfg.localZone;
    h = stageFigure('Producer dispatch detail',18);
    tiledlayout(h,4,1,'TileSpacing','compact','Padding','compact');
    ax = nexttile; plot(ax,t,4*[ESS15.pv_ac_in_kWh(z)+ESS15.pv_ac_out_kWh(z)+ESS15.pv_dc_used_kWh(z),ESS15.load_kWh(z)]);
    ylabel(ax,'Power [kW]'); legend(ax,{'PV used','Demand'},'Location','best'); grid(ax,'on');
    ax = nexttile; plot(ax,t,[ESS15.grid_W(z)/1000,4*ESS15.grid_meter_net_kWh(z)]); yline(ax,0,':');
    ylabel(ax,'Grid [kW]'); legend(ax,{'Simulated','Measured net'},'Location','best'); grid(ax,'on');
    ax = nexttile; plot(ax,t,[ESS15.battery_W(z),ESS15.battery_measured_dc_W(z)]/1000); yline(ax,0,':');
    ylabel(ax,'Battery [kW]'); legend(ax,{'Simulated','Measured DC'},'Location','best'); grid(ax,'on');
    ax = nexttile; plot(ax,t,[ESS15.soc_mean_pct(z),ESS15.soc_reference_pct(z)]); yline(ax,cfg.socMin_pct,':');
    ylabel(ax,'SoC [%]'); ylim(ax,[0 105]); legend(ax,{'Simulated mean','Reported mean','Reserve'},'Location','best'); grid(ax,'on');
    savePlot(h,out,'ESS_dispatch_detail',cfg.savePlots);
end

%% Local functions
function id = checkRunIDs(stages)
    ids = strings(1,numel(stages));
    for j = 1:numel(stages)
        s = stages{j};
        if isfield(s,'Metadata') && isfield(s.Metadata,'VRMRunID')
            ids(j) = string(s.Metadata.VRMRunID);
        end
    end
    known = ~ismissing(ids) & strlength(ids)>0;
    assert(numel(unique(ids(known)))<=1, ...
        'VRM run IDs differ between the load, VRM or component MATs. Use files from the same acquisition.');
    id = "";
    if any(known), id=ids(find(known,1)); end
    if any(~known), warning('One or more stage files lack a VRM run ID. Provenance is only partly verifiable.'); end
end

function Q=energySummary(R,label)
    Q=table(string(label),R.Time(1),R.Time(end)+minutes(15),height(R), ...
        sum(R.pv_ac_in_kWh+R.pv_ac_out_kWh+R.pv_dc_available_kWh), ...
        sum(R.load_kWh),sum(R.grid_import_kWh),sum(R.grid_export_kWh), ...
        sum(R.battery_charge_kWh),sum(R.battery_discharge_kWh), ...
        sum(R.multi_loss_kWh),sum(R.battery_loss_kWh),sum(R.pv_dc_curtailed_kWh), ...
        R.battery_start_kWh(1),R.battery_end_kWh(end),sum(R.battery_delta_kWh), ...
        sum(R.SystemResidual_kWh),'VariableNames',{'Scenario','StartUTC','EndUTCExclusive', ...
        'Intervals','PVAvailable_kWh','Load_kWh','GridImport_kWh','GridExport_kWh', ...
        'BatteryCharge_kWh','BatteryDischarge_kWh','MultiPlusLoss_kWh','BatteryLoss_kWh', ...
        'DCCurtailment_kWh','InitialStored_kWh','FinalStored_kWh','StorageChange_kWh','BalanceError_kWh'});
end
function Q=referenceComparison(R,label)
    % The external grid-meter series is complete on the requested replay grid.
    % Counter totals include any provisional zeros preserved by VRM.
    g=R.grid_meter_net_kWh;
    ref=[sum(R.grid_meter_import_kWh);sum(R.grid_meter_export_kWh); ...
        sum(max(g,0));sum(max(-g,0));sum(g); ...
        knownSum(R.battery_counter_charge_kWh);knownSum(R.battery_counter_discharge_kWh)];
    sim=[sum(R.grid_import_kWh);sum(R.grid_export_kWh);sum(R.grid_import_kWh); ...
        sum(R.grid_export_kWh);sum(R.grid_net_kWh); ...
        knownSum(R.battery_charge_kWh(isfinite(R.battery_counter_charge_kWh))); ...
        knownSum(R.battery_discharge_kWh(isfinite(R.battery_counter_discharge_kWh)))];
    names=["Grid import (gross)";"Grid export (gross)";"Grid import (net resolution)"; ...
        "Grid export (net resolution)";"Grid net";"Battery charge (counters)";"Battery discharge (counters)"];
    support=[repmat(height(R),5,1);nnz(isfinite(R.battery_counter_charge_kWh)); ...
        nnz(isfinite(R.battery_counter_discharge_kWh))];
    err=sim-ref; pct=nan(size(ref)); z=abs(ref)>1e-9; pct(z)=100*err(z)./abs(ref(z));
    Q=table(repmat(string(label),7,1),names,support,ref,sim,err,pct, ...
        'VariableNames',{'Period','Flow','Intervals','Measured_kWh','Simulated_kWh','Error_kWh','Error_pct'});
end
function Q = metricsRow(label,error,unit)
    error = error(isfinite(error));
    mae = NaN; rmse = NaN; bias = NaN;
    if ~isempty(error)
        mae = mean(abs(error));
        rmse = sqrt(mean(error.^2));
        bias = mean(error);
    end
    Q = table(string(label),string(unit),numel(error),mae,rmse,bias, ...
        'VariableNames',{'Subset','Unit','Intervals','MAE','RMSE','Bias'});
end
function Q=periodSummary(R,period,zone)
    local=R.Time;local.TimeZone=zone; [t,~,g]=unique(dateshift(local,'start',period));
    n=numel(t); s=@(v)accumarray(g,v,[n 1],@sum);
    if strcmp(period,'day'),finish=t+caldays(1);else,finish=t+calmonths(1);end
    Q=table(t,seconds(finish-t)/900,s(ones(height(R),1)), ...
        s(R.pv_ac_in_kWh+R.pv_ac_out_kWh+R.pv_dc_available_kWh),s(R.load_kWh), ...
        s(R.grid_import_kWh),s(R.grid_export_kWh),s(R.grid_meter_import_kWh), ...
        s(R.grid_meter_export_kWh),s(R.battery_charge_kWh),s(R.battery_discharge_kWh), ...
        s(R.multi_loss_kWh),s(R.battery_loss_kWh),s(R.pv_dc_curtailed_kWh), ...
        s(R.battery_delta_kWh),s(R.SystemResidual_kWh), ...
        'VariableNames',{'PeriodStartLocal','ExpectedIntervals','Intervals','PV_kWh','Load_kWh', ...
        'GridImport_kWh','GridExport_kWh','MeasuredImport_kWh','MeasuredExport_kWh', ...
        'BatteryCharge_kWh','BatteryDischarge_kWh','MultiPlusLoss_kWh','BatteryLoss_kWh', ...
        'Curtailed_kWh','StorageChange_kWh','BalanceError_kWh'});
    % Net at quarter-hour resolution first, then sum by local day or month.
    Q.MeasuredNetImport_kWh = s(max(R.grid_meter_net_kWh,0));
    Q.MeasuredNetExport_kWh = s(max(-R.grid_meter_net_kWh,0));
end
function total = knownSum(values)
    known = isfinite(values);
    total = NaN;
    if any(known), total = sum(values(known)); end
end
function Q=checkModel(b,m,c)
    % One-step synthetic tests using the loaded production models.
    t=datetime(2026,1,1,'TimeZone','UTC');
    b.Capacity_kWh=24;b.SOCMin_pct=10;b.SOCMax_pct=100;
    b.ChargePowerMax_W=12000;b.DischargePowerMax_W=12000;
    c.multiACChargeMax_W=12000;c.multiACDischargeMax_W=12000;
    c.initialSOC_pct=50;
    r=one(0,0,1,b,m,c,t); p1=abs(r.grid_W)<1e-4&&r.battery_discharge_kWh>0;
    r=one(1,0,0,b,m,c,t); p2=abs(r.grid_W)<1e-4&&r.battery_charge_kWh>0;
    r=one(0,1,0,b,m,c,t); p3=abs(r.grid_W)<1e-4&&r.battery_charge_kWh>0;
    c.initialSOC_pct=100;
    r=one(1,0,0,b,m,c,t); p4=r.grid_export_kWh>0&&abs(r.battery_delta_kWh)<1e-9;
    r=one(0,10,0,b,m,c,t); p5=r.pv_dc_curtailed_kWh>0&&r.grid_export_kWh>0;
    c.initialSOC_pct=10;
    r=one(0,0,1,b,m,c,t); p6=r.grid_import_kWh>0&&abs(r.battery_delta_kWh)<1e-9;
    c.initialSOC_pct=5;
    r=one(0,0,1,b,m,c,t); p7=abs(r.battery_start_kWh-r.battery_end_kWh)<1e-9;
    c.initialSOC_pct=50;
    r=one(0,0,10,b,m,c,t); p8=r.grid_import_kWh>0&&r.battery_discharge_kWh<=3+1e-9;
    b.Capacity_kWh=0;
    r=one(0,0,0,b,m,c,t); p9=r.grid_import_kWh>0&&r.battery_end_kWh==0;
    Q=table(["Load deficit";"AC PV surplus";"DC PV surplus";"Full battery AC export"; ...
        "DC PV curtailment at converter limit";"Battery at reserve";"Below reserve, no energy creation"; ...
        "Power-limited deficit";"Zero capacity, energized converter"], ...
        logical([p1;p2;p3;p4;p5;p6;p7;p8;p9]),'VariableNames',{'Test','Passed'});
end
function R=one(ac,dc,loadE,b,m,c,t)
    T=table(t,ac,0,dc,loadE,'VariableNames', ...
        {'Time','pv_ac_in_kWh','pv_ac_out_kWh','pv_dc_corrected_kWh','load_kWh'});
    R=ESS_model(T,b,m,c);
end
function T = thesisReport(R,summary,flows,metrics,cfg,initialSource)
    % Every value in this export describes the complete Austrian study year,
    % except the explicitly labelled state at the beginning of the replay.
    T = table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    add("StudyQuarters",height(R),"intervals","%d","Study year");
    add("CapacityKWh",cfg.capacity_kWh,"kWh","%g","Configured battery capacity");
    add("ReservePct",cfg.socMin_pct,"percent","%g","Fixed discharge reserve");
    add("MaxSOCPct",cfg.socMax_pct,"percent","%g","Upper charging limit");
    add("ACChargeLimitKW",cfg.multiACChargeMax_W/1000,"kW","%g","Assumed aggregate AC absorption limit");
    add("ACDischargeLimitKW",cfg.multiACDischargeMax_W/1000,"kW","%g","Assumed aggregate AC supply limit");
    add("InitialSOCPct",cfg.initialSOC_pct,"percent","%.1f",initialSource);
    add("MixedGridQuarters",nnz(R.grid_meter_import_kWh>0 & R.grid_meter_export_kWh>0), ...
        "intervals","%d","Meter recorded import and export");
    for direction = ["Import","Export"]
        stem = "Grid"+direction;
        row = flows.Flow=="Grid "+lower(direction)+" (gross)";
        net = flows.Flow=="Grid "+lower(direction)+" (net resolution)";
        add(stem+"MeterMWh",flows.Measured_kWh(row)/1000,"MWh","%.2f","Gross external meter register");
        add(stem+"MeterNetMWh",flows.Measured_kWh(net)/1000,"MWh","%.2f","After netting each measured quarter-hour");
        add(stem+"SimMWh",flows.Simulated_kWh(net)/1000,"MWh","%.2f","Simulated quarter-hour balances");
    end
    keys = ["NetGrid","SOC","BatteryPower","MultiAC"];
    for j = 1:height(metrics)
        key = keys(j); unit = metrics.Unit(j); q = metrics.Subset(j);
        add(key+"Pairs",metrics.Intervals(j),"intervals","%d",q);
        add(key+"MAE",metrics.MAE(j),unit,"%.2f",q);
        add(key+"Bias",metrics.Bias(j),unit,"%.2f",q);
    end
    add("LoadReviewQuarters",nnz(R.LoadReview),"intervals","%d","Demand flagged upstream");
    add("PVReviewQuarters",nnz(R.PVReview),"intervals","%d","PV flagged upstream");
    known = isfinite(R.soc_reserve_setting_pct);
    add("ReportedReserveQuarters",nnz(known),"intervals","%d","Available VRM configured minimum SoC");
    add("DifferentReserveQuarters",nnz(known & abs(R.soc_reserve_setting_pct-cfg.socMin_pct)>1e-6), ...
        "intervals","%d","Reported minimum SoC differs from fixed replay reserve");
    add("MaxBalanceResidualKWh",max(abs(R.SystemResidual_kWh)),"kWh","%.12f","Maximum absolute energy residual");
    add("StudyLoadMWh",summary.Load_kWh/1000,"MWh","%.2f","Reconstructed household demand");
    first = cfg.annualStartUTC; last = cfg.annualEndUTCExclusive;
    first.Format = "yyyy-MM-dd'T'HH:mm:ss'Z'"; last.Format = first.Format;
    T.PeriodStartUTC = repmat(string(first),height(T),1);
    T.PeriodEndUTCExclusive = repmat(string(last),height(T),1);
    T.GeneratedUTC = repmat(string(datetime('now','TimeZone','UTC','Format',first.Format)),height(T),1);
    function add(key,value,unit,fmt,context)
        display = "NA";
        if isfinite(value), display=string(sprintf(fmt,value)); end
        T(end+1,:) = {key,value,unit,display,string(context)};
    end
end

function writeReport(T,path)
    temp = [tempname(fileparts(char(path))) '.csv'];
    try
        writetable(T,temp,'Encoding','UTF-8','QuoteStrings',false);
        movefile(temp,path,'f');
    catch err
        if isfile(temp), delete(temp); end
        rethrow(err);
    end
    fprintf('Saved %s\n',path);
end

function h = stageFigure(name,height_cm)
    h = figure('Name',name,'Color','white','Units','centimeters','Position',[2 2 17 height_cm]);
end

function plotMonthly(M,out,cfg,netted)
    % Month names follow the Austrian calendar, including both clock changes.
    if netted
        imp = M.MeasuredNetImport_kWh; expEnergy = M.MeasuredNetExport_kWh;
        measuredLabel = 'Meter (quarter-hour net)'; filename = 'ESS_monthly_grid_replay';
    else
        imp = M.MeasuredImport_kWh; expEnergy = M.MeasuredExport_kWh;
        measuredLabel = 'Meter registers'; filename = 'ESS_monthly_grid';
    end
    h = stageFigure('Producer grid exchange by month',11);
    layout = tiledlayout(h,2,1,'TileSpacing','compact','Padding','compact');
    ax1 = nexttile(layout); ix = 1:height(M);
    bars = bar(ax1,ix,[imp,M.GridImport_kWh]/1000,'grouped');
    ylabel(ax1,'Import [MWh]'); grid(ax1,'on');
    ax2 = nexttile(layout);
    bar(ax2,ix,[expEnergy,M.GridExport_kWh]/1000,'grouped');
    ylabel(ax2,'Export [MWh]'); grid(ax2,'on');
    for ax = [ax1,ax2]
        xlim(ax,[0.5 height(M)+0.5]); xticks(ax,ix);
    end
    xticklabels(ax1,[]);
    monthLabels = M.PeriodStartLocal;
    monthLabels.Format = 'MMM yy';
    xticklabels(ax2,string(monthLabels)); xtickangle(ax2,40);
    lg = legend(ax1,bars,{measuredLabel,'Simulated'},'Orientation','horizontal','Box','off');
    lg.Layout.Tile = 'south';
    savePlot(h,out,filename,cfg.savePlots);
end

function savePlot(h,out,name,enabled)
    if ~enabled, return; end
    path = fullfile(out,[name '.png']);
    drawnow;
    exportgraphics(h,path,'Resolution',300);
    info = dir(path);
    assert(~isempty(info) && info.bytes>0,'Expected a saved plot at %s.',path);
    savefig(h,fullfile(out,[name '.fig']));
    fprintf('Figure saved: %s\n',path);
end
