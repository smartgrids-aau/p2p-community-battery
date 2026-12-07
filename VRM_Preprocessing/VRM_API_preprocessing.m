%% VRM API measurement preprocessing
% Purpose      Prepare historical energy statistics and native physical measurements
%              for producer reconstruction and component identification in MATLAB.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  September–December 2026
%
% Run          Place this script in VRM_Preprocessing and run the complete file.
% Reference    Victron Energy, VRM API documentation (victron:vrm-api in the thesis).
% Input        VRM_API_acquisition.py export under #Data_Input/Victron.
%              Required: VRM_Request_Audit.csv, VRM_Series_Audit.csv,
%              VRM_Stats_Raw.csv, VRM_Graph_Raw.csv and the completed --thesis
%              acquisition receipt. Both time resolutions come from this V6 export.
% Output       api_results/VRM_API_preprocessed.mat is the downstream interface.
%              API15 contains quarter-hour data; measurements holds native Graph
%              data from the same raw export. API_Output_Index.csv describes the current
%              run's CSV exports and their corresponding MAT variables.
%              VRM_Data_Availability.png and .fig show both measurement periods.
%              thesis_results/VRM_API_preprocessing.csv contains the native
%              dates, cadence and component pair counts used in the thesis.
%              AC_PV_synchronization reports core quality on its study grid.
% Conventions  Statistics use UTC interval starts. Energy is in kWh and power
%              in W. Positive net battery energy denotes charging. VRM codes
%              and existing table fields retain their original spelling.
% Quality      Delta codes: 0 unknown, 1 returned, 2 provisional zero,
%              3 invalid/conflicting. Flags accompany all zero assumptions.
% AI support   AI tools assisted with restructuring, CSV indexing, UTC request
%              windows, the diagnostic plots and the thesis result exports.
clearvars; clc; close all;

%% 1. Configuration and project-relative input selection
% Acquisition selection and historical reporting window
cfg.selectFilesAgain = true; % true opens the folder picker for this run
cfg.exportName = "VRM_API_Export_V6"; % under this project's #Data_Input/Victron
cfg.periodMode = "auto"; % auto: full EnergyCore request envelope; manual: UTC below
cfg.startDate = datetime(2025,8,1,'TimeZone','UTC');
cfg.endDate = datetime(2026,11,29,'TimeZone','UTC'); % exclusive
cfg.fillAbsentDeltas = true; % provisional, core only, with returned window + both SOC
cfg.makeSparseReferenceCandidates = true; % dpE/grid/allocations, separately flagged

% Native Graph timing and stability diagnostics
cfg.readGraph = true; % native timestamps; no interpolation/resampling
cfg.preparePhysicalGraph = true;
cfg.graphDtValid_s = [50 70];
cfg.graphStableStep_W = 100;
cfg.graphStableMinAC_W = 500;

% Reports and figures
cfg.writeGraphMeasurementCSV = false; % full table already in MAT
cfg.writeCSV = true; % canonical API15 and audits; full raw wide data in MAT
cfg.writeThesisResults = true; % publish the native metrics even when the optional CSV reports are off
cfg.thesisResultsFolder = 'thesis_results'; % relative to the project folder
cfg.writeWideCSV = false; % optional full raw Stats15 table
cfg.makePlots = true; % master switch for all figures
cfg.plotDetailedDiagnostics = true; % daily, reference, quality and native Graph diagnostics
cfg.plotAvailability = true; % additional two-row timeline
cfg.savePlots = true;

% Installation-specific calendar, meter instances and review limits
cfg.localZone = 'Europe/Vienna';
cfg.studyStartLocal = datetime(2025,10,1,'TimeZone',cfg.localZone); % initial plot markers before the synchronization period has been published
cfg.firmwareUpdateDay = datetime(2026,9,23,'TimeZone',cfg.localZone);
cfg.counterDecreaseTol_kWh = 0.001;
cfg.pvInstances = [40 20 334 335]; % verified installation mapping; change if needed
cfg.pvNames = ["huawei","fronius","shed","fence"];
cfg.pvReviewPower_W = [16500 4500 5000 1000]; % review thresholds, not clipping
cfg.gridInstance = 30;
scriptFolder = fileparts(mfilename('fullpath'));
assert(~isempty(scriptFolder),'Save this script before running it.');
projectFolder = fileparts(scriptFolder); % stage directory is directly under repository root
dataFolder = fullfile(projectFolder,'#Data_Input','Victron');
outFolder = fullfile(scriptFolder,'api_results');
sourceFolder = selectSource(dataFolder,cfg.exportName,cfg.selectFilesAgain);
receiptFile=fullfile(sourceFolder,'VRM_Thesis_Acquisition.json');
assert(isfile(receiptFile),'Missing V6 acquisition receipt in %s. Run VRM_API_acquisition.py --thesis to completion.',sourceFolder);
Acquisition=jsondecode(fileread(receiptFile));
assert(strcmp(Acquisition.Profile,'V6-thesis') && Acquisition.CommonNativeDays>0, ...
    'Expected the completed V6 statistics and Graph acquisition.');
assert(cfg.readGraph && cfg.preparePhysicalGraph,'The V6 model stage requires readGraph and preparePhysicalGraph.');
fprintf('Unified API source: %s\n',sourceFolder);

%% 2. Read and audit the acquisition manifest
requestFile=fullfile(sourceFolder,'VRM_Request_Audit.csv');
seriesFile=fullfile(sourceFolder,'VRM_Series_Audit.csv');
WindowAudit=readTextCSV(requestFile); SeriesAudit=readTextCSV(seriesFile);
assert(all(ismember({'Group','Kind','Interval','StartUTC','EndUTCExclusive','Status','Rows','JSONFile'},WindowAudit.Properties.VariableNames)),'Unexpected request audit schema.');
assert(all(ismember({'Group','Kind','Interval','Code','Instance','SeriesPath','StartUTC','EndUTCExclusive','NumericRows','ReturnedRows','DuplicateRows','OutsideWindow','OffGrid','Status','JSONFile'},SeriesAudit.Properties.VariableNames)),'Unexpected series audit schema.');
WindowAudit.Start_ms=toEpochBoundary(WindowAudit.StartUTC);
WindowAudit.End_ms=toEpochBoundary(WindowAudit.EndUTCExclusive);
WindowAudit.Rows=str2double(WindowAudit.Rows);
assert(all(WindowAudit.End_ms>WindowAudit.Start_ms),'Invalid request interval.');
assert(all(isfinite(WindowAudit.Rows)&WindowAudit.Rows>=0&WindowAudit.Rows==round(WindowAudit.Rows)),'Invalid request row counts.');
assert(numel(unique(WindowAudit.JSONFile))==height(WindowAudit),'Repeated JSON file in request manifest.');
SeriesAudit.Start_ms=toEpochBoundary(SeriesAudit.StartUTC);
SeriesAudit.End_ms=toEpochBoundary(SeriesAudit.EndUTCExclusive);
for f=["NumericRows","ReturnedRows","DuplicateRows","OutsideWindow","OffGrid"]
    SeriesAudit.(f)=str2double(SeriesAudit.(f));
end
[ok,si]=ismember(SeriesAudit.JSONFile,WindowAudit.JSONFile);
assert(all(ok),'Series audit references unknown request.');
assert(all(SeriesAudit.Start_ms==WindowAudit.Start_ms(si) & SeriesAudit.End_ms==WindowAudit.End_ms(si) & SeriesAudit.Group==WindowAudit.Group(si) & SeriesAudit.Kind==WindowAudit.Kind(si) & SeriesAudit.Interval==WindowAudit.Interval(si)),'Series/request metadata mismatch.');
PendingRequests=table();
if isfile(fullfile(sourceFolder,'VRM_Pending_Requests.csv'))
    PendingRequests=readTextCSV(fullfile(sourceFolder,'VRM_Pending_Requests.csv'));
end
assert(isempty(PendingRequests),'The acquisition has pending requests. Resume VRM_API_acquisition.py --thesis.');
core=WindowAudit.Group=="EnergyCore" & WindowAudit.Kind=="Stats" & WindowAudit.Interval=="15mins";
assert(any(core),'EnergyCore requests missing. Include EnergyCore in the unified acquisition.');
if cfg.periodMode=="auto"
    % API15 represents complete 15-minute intervals. Keep partial edge data in raw exports.
    start_ms=900000*ceil(max(min(WindowAudit.Start_ms(core)),toEpochBoundary(string(Acquisition.StatsStartUTC)))/900000);
    end_ms=900000*floor(min(max(WindowAudit.End_ms(core)),toEpochBoundary(string(Acquisition.EndUTCExclusive)))/900000);
    assert(end_ms>start_ms,'Requested period contains no complete 15-minute interval for API15.');
elseif cfg.periodMode=="manual"
    assert(~isempty(cfg.startDate.TimeZone)&&~isempty(cfg.endDate.TimeZone),'Manual dates must have time zones.');
    start_ms=round(posixtime(cfg.startDate)*1000); end_ms=round(posixtime(cfg.endDate)*1000);
else
    error('Unknown cfg.periodMode.');
end
assert(end_ms>start_ms && mod(start_ms,900000)==0 && mod(end_ms,900000)==0,'Period must align with 15-min UTC grid.');
q=(start_ms:900000:end_ms-900000)'; Time=asTime(q); n=numel(q);
fprintf('Historical grid: %s to %s UTC exclusive; %d bins.\n',char(string(Time(1))),char(string(asTime(end_ms))),n);

%% 3. Import statistics; preserve every distinct Group/Code/Instance channel
[R,StatsImportAudit,InvalidStats]=readRaw(fullfile(sourceFolder,'VRM_Stats_Raw.csv'),WindowAudit,"Stats");
assert(~isempty(R),'No statistics records in unified export.');
assert(all(ismember(R.Interval,["15mins","hours"])),'Unknown statistics interval; source remains unchanged.');
% Full raw CSV remains immutable. Numeric columns are aligned without filling.
% Non-numeric, nonempty original values (e.g. firmware strings) are saved separately.
NonNumericStats=R(~isfinite(str2double(R.Value)) & R.Value~="",:);
Q=R(R.Interval=="15mins",:);
OutsideSelectedStats=Q(Q.Timestamp_ms<start_ms | Q.Timestamp_ms>=end_ms,:);
Q=Q(Q.Timestamp_ms>=start_ms & Q.Timestamp_ms<end_ms,:);
SA=SeriesAudit(SeriesAudit.Kind=="Stats" & SeriesAudit.Interval=="15mins",:);
% Never infer zero from a source window with a raw count mismatch or invalid rows.
badFiles=unique([StatsImportAudit.JSONFile(StatsImportAudit.CountMismatch);InvalidStats.JSONFile]);
SA.NumericRows(ismember(SA.JSONFile,badFiles))=0;
[Stats15,Stats15Min,Stats15Max,Stats15Returned,Stats15Conflict,Stats15WindowReturned,ChannelMap,DuplicateStats]=pivotNumeric(Q,SA,q,true);
ChannelMap=annotateStats(ChannelMap);
clear Q
% Hourly data remain separate; never mix hourly and quarter-hour values.
HourlyStats=struct(); HourlyChannelMap=table(); DuplicateHourly=table();
H=R(R.Interval=="hours",:);
if ~isempty(H)
    hq=(min(H.Timestamp_ms):3600000:max(H.Timestamp_ms))';
    [HourlyStats.Values,HourlyStats.Min,HourlyStats.Max,HourlyStats.Returned,HourlyStats.Conflict,HourlyStats.WindowReturned,HourlyChannelMap,DuplicateHourly]=pivotNumeric(H,SeriesAudit(SeriesAudit.Interval=="hours",:),hq,true);
end
clear H R
fprintf('Statistics: %d distinct 15-minute channels; %d conflicting or duplicate timestamp groups.\n',height(ChannelMap),height(DuplicateStats));

%% 4. Canonical historical channels (API15)
% EnergyCore is authoritative for the core historical deltas and SOC.
% The duplicate MPPT/Battery group values are preserved in Stats15 for comparison.
API15=table(Time);
get=@(g,c,i) channel(Stats15,g,c,i);
[API15.SOC_pct,API15.SOCMin_pct,API15.SOCMax_pct,API15.SOCBothPresent]=socChannels(Stats15,Stats15Min,Stats15Max);
API15.SystemSOC_pct=get("EnergyCore","bs","");
API15.SystemSOCMin_pct=channel(Stats15Min,"EnergyCore","bs","");
API15.SystemSOCMax_pct=channel(Stats15Max,"EnergyCore","bs","");
API15.SOCDifference_pct=API15.SOC_pct-API15.SystemSOC_pct;
fields=["MPPTYield","BatteryCharge","BatteryDischarge"]; codes=["dYU","dH22","dH21"];
Quality=table();
for j=1:3
    [raw,x,qual,win]=deltaCandidate(Stats15,Stats15Returned,Stats15Conflict,Stats15WindowReturned,"EnergyCore",codes(j),"",API15.SOCBothPresent,cfg.fillAbsentDeltas,false);
    f=fields(j); API15.(f+"Raw_kWh")=raw;
    API15.(f+"Candidate_kWh")=x; API15.(f+"QualityCode")=qual;
    API15.(f+"WindowReturned")=win;
    Quality=appendTable(Quality,qualityRows(f,x,qual)); %#ok<AGROW>
end
API15.mppt_yield_kWh=API15.MPPTYieldCandidate_kWh;
API15.bat_charge_kWh=API15.BatteryChargeCandidate_kWh;
API15.bat_discharge_kWh=API15.BatteryDischargeCandidate_kWh;
API15.bat_net_kWh=API15.bat_charge_kWh-API15.bat_discharge_kWh;
API15.BatteryNetCandidate_kWh=API15.bat_net_kWh;
% One kWh in a 0.25 h bin corresponds to 4000 W of interval-average power.
API15.mppt_yield_W=4000*API15.mppt_yield_kWh;
API15.bat_charge_W=4000*API15.bat_charge_kWh;
API15.bat_discharge_W=4000*API15.bat_discharge_kWh;
API15.bat_net_W=4000*API15.bat_net_kWh;
API15.bat_soc_pct=API15.SOC_pct;
API15.BothDirections=API15.bat_charge_kWh>0 & API15.bat_discharge_kWh>0;
API15.BatteryBothDirectionsReturned=API15.BatteryChargeQualityCode==1 & API15.BatteryDischargeQualityCode==1;
API15.AllDeltasAbsent=~(channelFlag(Stats15Returned,"EnergyCore","dYU","")|channelFlag(Stats15Returned,"EnergyCore","dH22","")|channelFlag(Stats15Returned,"EnergyCore","dH21",""));
API15.AnyProvisionalZero=any([API15.MPPTYieldQualityCode,API15.BatteryChargeQualityCode,API15.BatteryDischargeQualityCode]==2,2);
API15.EnergyComplete=all(isfinite([API15.mppt_yield_kWh,API15.bat_charge_kWh,API15.bat_discharge_kWh]),2);
API15.Complete=API15.EnergyComplete & API15.SOCBothPresent;
local=Time; local.TimeZone=cfg.localZone;
API15.FirmwareRegime=repmat("Before_v3.80",n,1);
API15.FirmwareRegime(local>=cfg.firmwareUpdateDay+caldays(1))="After_v3.80";
API15.FirmwareRegime(local>=cfg.firmwareUpdateDay & local<cfg.firmwareUpdateDay+caldays(1))="Update_day_excluded";
API15.Review=API15.AnyProvisionalZero | ~API15.Complete | API15.FirmwareRegime=="Update_day_excluded";

%% 5. Historical reference energy (no replacement of local inverter/grid data)
% For per-device deltas, omit provisional zeros before the first and after the
% last returned numerical value. No commissioning date is inferred.
for j=1:numel(cfg.pvInstances)
    inst=string(cfg.pvInstances(j)); f="vrm_pv_"+cfg.pvNames(j);
    [raw,x,qual]=deltaCandidate(Stats15,Stats15Returned,Stats15Conflict,Stats15WindowReturned,"PVDeltaInstances","dpE",inst,API15.SOCBothPresent,cfg.makeSparseReferenceCandidates,true);
    API15.(f+"_raw_kWh")=raw; API15.(f+"_kWh")=x; API15.(f+"_QualityCode")=qual;
    API15.(f+"_PowerReview")=isfinite(raw)&(4000*raw>cfg.pvReviewPower_W(j)|raw<0);
    API15.(f+"_W")=sum([get("PVPowerInstances","pP1",inst),get("PVPowerInstances","pP2",inst),get("PVPowerInstances","pP3",inst)],2);
    API15.(f+"_counter_kWh")=get("PVCounterInstances","pf",inst);
    Quality=appendTable(Quality,qualityRows(f,x,qual)); %#ok<AGROW>
end
for j=1:2
    c=["dgb","dgs"]; f=["vrm_grid_import","vrm_grid_export"]; name=f(j);
    [raw,x,qual]=deltaCandidate(Stats15,Stats15Returned,Stats15Conflict,Stats15WindowReturned,"GridDeltaInstances",c(j),string(cfg.gridInstance),API15.SOCBothPresent,cfg.makeSparseReferenceCandidates,false);
    API15.(name+"_raw_kWh")=raw; API15.(name+"_kWh")=x; API15.(name+"_QualityCode")=qual;
    Quality=appendTable(Quality,qualityRows(name,x,qual)); %#ok<AGROW>
end
API15.vrm_grid_net_kWh=API15.vrm_grid_import_kWh-API15.vrm_grid_export_kWh;
% Allocation deltas are not physical measurements. A valid kwh series is
% evidence of a returned allocation window, not of correctness of individual flows.
% Keep returned channels separate, flag every assumed zero.
for c=["Pc","Gc","Bc","Pb","Pg","Bg","Gb"]
    [raw,x,qual]=deltaCandidate(Stats15,Stats15Returned,Stats15Conflict,Stats15WindowReturned,"Allocations",c,"",API15.SOCBothPresent,cfg.makeSparseReferenceCandidates,false);
    API15.("alloc_"+c+"_raw_kWh")=raw; API15.("alloc_"+c+"_kWh")=x; API15.("alloc_"+c+"_QualityCode")=qual;
    Quality=appendTable(Quality,qualityRows("alloc_"+c,x,qual)); %#ok<AGROW>
end
API15.vrm_load_allocation_kWh=API15.alloc_Pc_kWh+API15.alloc_Gc_kWh+API15.alloc_Bc_kWh;
API15.vrm_load_allocation_W=4000*API15.vrm_load_allocation_kWh;

%% 6. Available 15-minute physical reference quantities
% No assumption that these calculated channels are independent measurements.
% A sum containing missing phase data stays NaN. No clipping or efficiency model.
API15.vrm_load_W=get("LoadConsumption","consumption","");
for k=1:3
    p=string(k);
    API15.("vrm_load_L"+p+"_W")=get("LoadPhases","a"+p,"");
    API15.("vrm_load_out_L"+p+"_W")=get("LoadPhases","o"+p,"");
    API15.("multi_in"+p+"_W")=get("MultiPower","IP"+p,"");
    API15.("multi_out"+p+"_W")=get("MultiPower","OP"+p,"");
    API15.("vrm_grid_L"+p+"_W")=get("SystemPower","g"+p,"");
    inCode=["Pi","Pi2","Pi3"]; outCode=["P","P2","P3"];
    API15.("vrm_pv_in_L"+p+"_W")=get("SystemPower",inCode(k),"");
    API15.("vrm_pv_out_L"+p+"_W")=get("SystemPower",outCode(k),"");
end
API15.vrm_load_phase_sum_W=sum(API15{:,cellstr("vrm_load_L"+string(1:3)+"_W")},2);
API15.vrm_load_out_W=sum(API15{:,cellstr("vrm_load_out_L"+string(1:3)+"_W")},2);
API15.vrm_load_in_W=API15.vrm_load_phase_sum_W-API15.vrm_load_out_W;
API15.vrm_load_kWh=API15.vrm_load_W/4000;
API15.vrm_grid_W=sum(API15{:,cellstr("vrm_grid_L"+string(1:3)+"_W")},2);
API15.vrm_pv_ac_in_W=sum(API15{:,cellstr("vrm_pv_in_L"+string(1:3)+"_W")},2);
API15.vrm_pv_ac_out_W=sum(API15{:,cellstr("vrm_pv_out_L"+string(1:3)+"_W")},2);
API15.multi_ac_in_W=sum(API15{:,cellstr("multi_in"+string(1:3)+"_W")},2);
API15.multi_ac_out_W=sum(API15{:,cellstr("multi_out"+string(1:3)+"_W")},2);
API15.multi_ac_W=API15.multi_ac_in_W-API15.multi_ac_out_W;
API15.multi_V=get("MultiPower","CV",""); API15.multi_A=get("MultiPower","CI","");
API15.multi_vebus_reported_W=get("SystemPower","vp",""); % preserve reported sign
API15.mppt_input_W=get("MPPT","PVP",""); API15.mppt_dc_W=get("MPPT","ScW","");
API15.mppt_input_kWh=API15.mppt_input_W/4000; API15.mppt_dc_kWh=API15.mppt_dc_W/4000;
API15.mppt_V=get("MPPT","ScV",""); API15.mppt_A=get("MPPT","ScI","");
API15.mppt_yield_counter_kWh=get("MPPT","YU","");
API15.bat_dc_W=get("SystemPower","bp",""); % reported system battery power
API15.bat_V=get("Battery","V",""); API15.bat_A=get("Battery","I","");
API15.bat_temp_C=get("Battery","BT",""); API15.bat_soh_pct=get("Battery","SOH","");
API15.bat_capacity_Ah=get("Battery","ca","");
API15.bat_cell_max_V=get("Battery","McV",""); API15.bat_cell_min_V=get("Battery","mcV","");
API15.bat_limit_charge_A=get("Battery","mcc",""); API15.bat_limit_discharge_A=get("Battery","mdc","");
API15.bat_charged_kWh=get("Battery","H22",""); API15.bat_discharged_kWh=get("Battery","H21","");
API15.ess_soc_limit_pct=get("ESSSettings","ssl","");
API15.ess_min_soc_pct=get("ESSSettings","H4ms","");
% Counter levels are aggregated statistics, NOT interval increments.
CounterAudit=table();
for k=1:10
    c="t"+string(k); f="Multi_"+c;
    % EnergyCore and MultiEnergy overlap; keep both raw versions in Stats15.
    if ismember(k,[1 3 5 7]), source="EnergyCore"; else, source="MultiEnergy"; end
    x=get(source,c,""); API15.(f+"_kWh")=x;
    API15.(f+"Min_kWh")=channel(Stats15Min,source,c,"");
    API15.(f+"Max_kWh")=channel(Stats15Max,source,c,"");
    dec=[false;diff(x)<-cfg.counterDecreaseTol_kWh]; API15.(f+"Decrease")=dec;
    if any(dec)
        idx=find(dec); CounterAudit=appendTable(CounterAudit,table(Time(idx),repmat(source,numel(idx),1),repmat(c,numel(idx),1),x(idx-1),x(idx),x(idx)-x(idx-1),'VariableNames',{'Time','Group','Code','Previous_kWh','Current_kWh','Change_kWh'})); %#ok<AGROW>
    end
end
API15.ReferenceAvailable=any(isfinite([API15.vrm_load_W,API15.mppt_input_W,API15.mppt_dc_W,API15.multi_ac_W,API15.bat_dc_W]),2);
API15.ReferenceComplete=all(isfinite([API15.vrm_load_W,API15.mppt_input_W,API15.mppt_dc_W,API15.multi_ac_W,API15.bat_dc_W]),2);
% A convenience reference slice, retaining internal gaps. API15 remains primary.
ref=find(API15.ReferenceAvailable); Reference15=API15([],:);
if ~isempty(ref), Reference15=API15(ref(1):ref(end),:); end

%% 7. Detailed Graph data at native timestamps
% Separate tables per query group retain asynchronous sampling and device identity.
% No 1-minute grid is imposed, no previous-value hold, no integration yet.
APIHighRes=struct(); GraphChannelMap=table(); GraphImportAudit=table();
InvalidGraph=table(); NonNumericGraph=table(); DuplicateGraph=table();
graphFile=fullfile(sourceFolder,'VRM_Graph_Raw.csv');
if cfg.readGraph && isfile(graphFile)
    % The V6 exporter writes whole request files in manifest order. Import one
    % device group at a time to avoid holding the entire long-form CSV in memory.
    graphWindows = WindowAudit(WindowAudit.Kind=="Graph",:);
    groups = unique(graphWindows.Group,'stable');
    offsets = [0;cumsum(graphWindows.Rows)];
    nativeStart=toEpochBoundary(string(Acquisition.NativeStartUTC));
    nativeEnd=toEpochBoundary(string(Acquisition.EndUTCExclusive));
    for j=1:numel(groups)
        g=groups(j);
        ix=find(graphWindows.Group==g);
        assert(all(diff(ix)==1),'Graph request files for %s are out of manifest order.',char(g));
        if offsets(ix(end)+1)==offsets(ix(1)), continue; end
        lines=[2+offsets(ix(1)),1+offsets(ix(end)+1)];
        if offsets(ix(end)+1)==offsets(end), lines(2)=Inf; end
        [X,counts,invalid]=readRaw(graphFile,graphWindows(ix,:),"Graph",lines);
        GraphImportAudit=appendTable(GraphImportAudit,counts);
        InvalidGraph=appendTable(InvalidGraph,invalid);
        NonNumericGraph=appendTable(NonNumericGraph,X(~isfinite(str2double(X.Value))&X.Value~="",:));
        X=X(X.Timestamp_ms>=nativeStart & X.Timestamp_ms<nativeEnd,:);
        if isempty(X), continue; end
        tq=unique(X.Timestamp_ms);
        field=matlab.lang.makeValidName(char(g));
        [V,Vmin,Vmax,Present,Conflict,~,Map,D]=pivotNumeric(X,SeriesAudit(SeriesAudit.Group==g & SeriesAudit.Kind=="Graph",:),tq,false);
        APIHighRes.(field)=struct('Values',V,'Min',Vmin,'Max',Vmax,'Returned',Present,'Conflict',Conflict);
        GraphChannelMap=appendTable(GraphChannelMap,Map); DuplicateGraph=appendTable(DuplicateGraph,D); %#ok<AGROW>
        fprintf('Graph %s: %d native timestamps, %d channels.\n',char(g),numel(tq),height(Map));
    end
    clear X V Vmin Vmax Present Conflict
end
assert(~isempty(fieldnames(APIHighRes)),'No native Graph rows in the selected V6 export. Inspect VRM_Series_Audit.csv.');

%% 8. Standardized high-resolution physical reference (exact timestamp joins)
measurements=table(); GraphPhysicalMap=table(); GraphPhysicalCoverage=table();
GraphPhysicalSummary=table(); GraphNativeCadence=table(); GraphBalanceReport=table();
if cfg.preparePhysicalGraph && ~isempty(fieldnames(APIHighRes))
    [measurements,GraphPhysicalMap,GraphPhysicalCoverage,GraphPhysicalSummary,GraphNativeCadence,GraphBalanceReport]=preparePhysicalGraph(APIHighRes,GraphChannelMap,cfg);
    disp(GraphNativeCadence); disp(GraphPhysicalSummary); disp(GraphPhysicalCoverage); disp(GraphBalanceReport);
end
assert(~isempty(measurements),'No physical native timestamps after mapping the V6 Graph channels.');
% Audit the channels the MultiPlus fit and its electrical balance checks read.
required = {'multi_in1_W','multi_in2_W','multi_in3_W','multi_out1_W','multi_out2_W','multi_out3_W', ...
    'multi_V','multi_A','bat_V','bat_A','mppt_input_W','mppt_dc_W','mppt_V','mppt_A'};
usable = isfinite(measurements{:,required});
missing = required(~any(usable,1));
assert(isempty(missing),'No finite native observations for: %s. Inspect Graph channel mapping and raw responses.',strjoin(missing,', '));
paired = all(usable,2);
assert(any(paired(1:end-1)&paired(2:end)&measurements.ValidTimeStep(2:end)), ...
    'No successive matched native AC and DC observations at the configured cadence.');
assert(any(measurements.BatteryPairAvailable),'No paired native battery power and valid state of charge.');
assert(any(API15.Complete),'Historical core energy channels have no complete quarter-hour.');
assert(~any(StatsImportAudit.CountMismatch) && ~any(GraphImportAudit.CountMismatch), ...
    'Raw CSV and request manifest row counts differ. Regenerate this V6 export.');
fprintf('V6 input: %d matched native AC/DC timestamps; %d historical quarter-hours.\n',nnz(paired),height(API15));

%% 9. Coverage and basic diagnostic reports (not physical model validation)
Summary=ChannelMap;
Summary.ExpectedBins=repmat(n,height(Summary),1);
Summary.Returned_pct=100*Summary.ReturnedBins/n;
Coverage=table(Time(1),asTime(end_ms),n,nnz(API15.Complete),nnz(~API15.Complete),100*mean(API15.Complete),nnz(API15.AnyProvisionalZero),nnz(API15.BothDirections),sumKnown(API15.mppt_yield_kWh),sumKnown(API15.bat_charge_kWh),sumKnown(API15.bat_discharge_kWh),sumKnown(API15.bat_net_kWh),height(Reference15),nnz(API15.ReferenceComplete),'VariableNames',{'StartUTC','EndUTCExclusive','ExpectedBins','CompleteBins','UnresolvedBins','Complete_pct','ProvisionalZeroBins','BothDirectionsBins','MPPTYield_kWh','BatteryCharge_kWh','BatteryDischarge_kWh','BatteryNet_kWh','ReferenceSpanBins','ReferenceCompleteBins'});
Daily=periodReport(API15,'day',cfg); Monthly=periodReport(API15,'month',cfg);
Unresolved=API15(~API15.Complete,:);
ReferenceCoverage=table();
for f=["vrm_load_W","mppt_input_W","mppt_dc_W","multi_ac_W","bat_dc_W","bat_soh_pct","bat_cell_max_V","bat_cell_min_V"]
    x=API15.(f); idx=find(isfinite(x)); a=NaT(1,1,'TimeZone','UTC'); b=a;
    if ~isempty(idx), a=Time(idx(1)); b=Time(idx(end)); end
    ReferenceCoverage=appendTable(ReferenceCoverage,table(f,nnz(isfinite(x)),a,b,'VariableNames',{'Channel','ValidBins','FirstUTC','LastUTC'})); %#ok<AGROW>
end
fprintf('\nCore historical coverage (provisional zeros are not physical zeros):\n'); disp(Coverage);
disp(Quality(ismember(Quality.Channel,fields),:)); disp(ReferenceCoverage); disp(Monthly);
if ~all(API15.Complete), warning('%d historical bins unresolved; no silent filling.',nnz(~API15.Complete)); end
if ~isempty(PendingRequests), fprintf('%d pending acquisition windows in source manifest.\n',height(PendingRequests)); end
if ~isempty(InvalidStats)||~isempty(InvalidGraph), warning('Invalid timestamp/window rows excluded from aligned tables; see InvalidStats/InvalidGraph.'); end
if any(StatsImportAudit.CountMismatch), warning('Raw statistics/request count mismatch; inspect StatsImportAudit.'); end
if ~isempty(GraphImportAudit)&&any(GraphImportAudit.CountMismatch), warning('Graph/request count mismatch; inspect GraphImportAudit.'); end

clear get
% Thesis values and diagnostics use the native table that the models will read.
nativeSource = 'current V6 acquisition';
[ThesisMetrics,ThesisNativeTimeUTC] = nativeThesisMetrics(measurements,nativeSource,cfg.fillAbsentDeltas);
disp(ThesisMetrics(:,{'Key','Display','Unit','Context'}));
nativeTime = ThesisNativeTimeUTC;
graphPlotData = measurements;

%% 10. Package the MAT interface and export the CSV reports
if ~isfolder(outFolder), mkdir(outFolder); end
Metadata = struct();
Metadata.Version = 'V6 unified physical Graph';
Metadata.Acquisition = Acquisition;
[~,stageRunID] = fileparts(tempname(outFolder));
Metadata.VRMRunID = stageRunID; % carried by both fitted parameter files
Metadata.SourceFolder = sourceFolder;
Metadata.IntervalMinutes = 15;
Metadata.ThesisGraphSummaryCSV = ""; % all counts are calculated from measurements
Metadata.TimeConvention = 'UTC interval start for statistics; native timestamp for Graph';
Metadata.EnergyUnit = 'kWh';
Metadata.PowerUnit = 'W';
Metadata.BatterySign = 'positive net = charging';
Metadata.MPPTBoundary = 'Raw API yield; no DC conversion correction';
Metadata.ZeroPolicy = 'Core: absence in a returned numeric window with both valid SOC channels; reference PV additionally restricted to first/last observed delta; quality 0 unknown, 1 valid returned, 2 provisional zero, 3 invalid/conflict';
Metadata.NativePolicy = 'No interpolation; raw per-group time union retained; physical table uses exact joins on union of finite primary physical power/voltage/current timestamps; sparse counter-only and SOC-only timestamps remain in native tables';
Metadata.SOCConvention = 'Aggregated SOC statistic, not necessarily boundary SOC';
Metadata.CounterPolicy = 'Counter levels preserved; decreases flagged only';
Metadata.ChannelIdentity = 'Group + exact case-sensitive Code + returned Instance; blank instance means ungrouped API response, not device 0';
Metadata.SourcePreservation = 'Original CSV and JSON files remain unchanged; nonnumeric values, min/max, returned masks, conflicts and out-of-period rows retained separately';
Metadata.GraphPhysicalPolicy='No resampling or fitted correction. Grid positive import; MultiPlus AC positive absorption; DC positive delivery to DC bus; battery positive charge (verify reported-sign comparisons). dt_s is preceding elapsed seconds, not a proven measurement integration interval. Native sparse counters remain authoritative.';
Metadata.SourceProjectRelative = "";
prefix = [projectFolder filesep];
if startsWith(sourceFolder,prefix,'IgnoreCase',ispc)
    Metadata.SourceProjectRelative = replace(string(sourceFolder(numel(prefix)+1:end)),filesep,"/");
end
% Keep the established top-level names: subsequent stages load selected variables.
% The CSV catalogue binds each filename to its MAT variable, category and table.
% Copy-on-write table references avoid reassembling the measurement arrays.
reports = {
    'API15', 'API15', 'Historical data', true, API15; ...
    'API_Coverage', 'Coverage', 'Coverage', true, Coverage; ...
    'API_Summary', 'Summary', 'Coverage', true, Summary; ...
    'API_Quality', 'Quality', 'Quality', true, Quality; ...
    'API_ThesisMetrics', 'ThesisMetrics', 'Thesis metrics', true, ThesisMetrics; ...
    'API_Reference_Coverage', 'ReferenceCoverage', 'Coverage', true, ReferenceCoverage; ...
    'API_Daily', 'Daily', 'Period totals', true, Daily; ...
    'API_Monthly', 'Monthly', 'Period totals', true, Monthly; ...
    'API_Counter_Decreases', 'CounterAudit', 'Quality', true, CounterAudit; ...
    'API_Stats_Import_Audit', 'StatsImportAudit', 'Import audit', true, StatsImportAudit; ...
    'API_Graph_Import_Audit', 'GraphImportAudit', 'Import audit', true, GraphImportAudit; ...
    'API_Channel_Map', 'ChannelMap', 'Channel map', true, ChannelMap; ...
    'API_Graph_Channel_Map', 'GraphChannelMap', 'Channel map', true, GraphChannelMap; ...
    'Graph_Physical_Map', 'GraphPhysicalMap', 'Channel map', true, GraphPhysicalMap; ...
    'Graph_Physical_Coverage', 'GraphPhysicalCoverage', 'Coverage', true, GraphPhysicalCoverage; ...
    'Graph_Physical_Summary', 'GraphPhysicalSummary', 'Coverage', true, GraphPhysicalSummary; ...
    'Graph_Native_Cadence', 'GraphNativeCadence', 'Timing', true, GraphNativeCadence; ...
    'Graph_Balance_Report', 'GraphBalanceReport', 'Balances', true, GraphBalanceReport; ...
    'Graph_Measurements', 'measurements', 'Native data', cfg.writeGraphMeasurementCSV && ~isempty(measurements), measurements; ...
    'Stats15', 'Stats15', 'Historical data', cfg.writeWideCSV, Stats15
};
OutputIndex = cell2table(reports(:,1:3),'VariableNames',{'File','MATVariable','Category'});
OutputIndex.File = string(OutputIndex.File) + ".csv";
OutputIndex.Rows = cellfun(@height,reports(:,5));
OutputIndex.ExportEnabled = cfg.writeCSV & cell2mat(reports(:,4));
OutputIndex.IncludedInRun = OutputIndex.ExportEnabled & (cellfun(@width,reports(:,5)) > 0);

stagedMAT = [tempname(outFolder) '.mat'];
try
    save(stagedMAT, ...
    'measurements','GraphPhysicalMap','GraphPhysicalCoverage','GraphPhysicalSummary','GraphNativeCadence', ...
    'GraphBalanceReport','API15','Reference15','Stats15','Stats15Min', ...
    'Stats15Max','Stats15Returned','Stats15Conflict','Stats15WindowReturned','ChannelMap', ...
    'HourlyStats','HourlyChannelMap','APIHighRes','GraphChannelMap','WindowAudit', ...
    'SeriesAudit','PendingRequests','StatsImportAudit','GraphImportAudit','InvalidStats', ...
    'InvalidGraph','OutsideSelectedStats','NonNumericStats','NonNumericGraph','DuplicateStats', ...
    'DuplicateHourly','DuplicateGraph','Summary','Coverage','Quality', ...
    'ReferenceCoverage','CounterAudit','Daily','Monthly','Unresolved', ...
    'Metadata','cfg','ThesisMetrics','ThesisNativeTimeUTC', ...
    'OutputIndex','-v7.3');
    saved = load(stagedMAT,'Metadata');
    assert(isfield(saved,'Metadata') && isfield(saved.Metadata,'VRMRunID') && ...
        strcmp(saved.Metadata.VRMRunID,stageRunID),'The staged VRM MAT is missing this run''s ID: %s',stagedMAT);
    [installed,message] = movefile(stagedMAT,fullfile(outFolder,'VRM_API_preprocessed.mat'),'f');
    assert(installed,'Could not publish the VRM MAT: %s',message);
    fprintf('Published VRM MAT: %s\nVRM run ID: %s\n',fullfile(outFolder,'VRM_API_preprocessed.mat'),stageRunID);
catch err
    removeTemporaryFile(stagedMAT);
    rethrow(err);
end
if cfg.writeCSV
    for k = find(OutputIndex.IncludedInRun)'
        writetable(utcText(reports{k,5}),fullfile(outFolder,OutputIndex.File(k)));
    end
    writetable(OutputIndex,fullfile(outFolder,'API_Output_Index.csv'));
end
if cfg.writeThesisResults
    publishThesisResults(ThesisMetrics,fullfile(projectFolder,cfg.thesisResultsFolder));
    [~,rows] = ismember(["ControllerPairs","MultiPlusPairs","BatteryPairs"],ThesisMetrics.Key);
    fprintf('Overleaf paired timestamps: controller %s | MultiPlus %s | battery %s.\n', ...
        ThesisMetrics.Display(rows(1)),ThesisMetrics.Display(rows(2)),ThesisMetrics.Display(rows(3)));
end
clear reports
% Inputs are resolved afresh each run. Machine-specific selection caches are unnecessary.

%% 11. Diagnostic figures and additional availability comparison
if cfg.makePlots && cfg.plotDetailedDiagnostics
    h=figure('Name','VRM API | historical energy and SOC');
    tiledlayout(3,1);
    nexttile;
    plot(Daily.PeriodStartLocal,Daily.MPPTYield_kWh);
    ylabel('Charge controller yield [kWh/day]');
    grid on;
    nexttile;
    plot(Daily.PeriodStartLocal,[Daily.BatteryCharge_kWh,Daily.BatteryDischarge_kWh]);
    ylabel('Battery [kWh/day]');
    legend('Charge','Discharge');
    grid on;
    nexttile;
    plot(Daily.PeriodStartLocal,Daily.SOCMean_pct);
    ylabel('Mean SOC [%]');
    ylim([0 100]);
    grid on;
    savePlot(h,outFolder,'API_Daily',cfg.savePlots);
    h=figure('Name','VRM API | available reference signals');
    tiledlayout(3,1);
    nexttile;
    plot(Time,API15.vrm_load_W/1000);
    ylabel('Reported load [kW]');
    grid on;
    nexttile;
    plot(Time,[API15.mppt_input_W,API15.mppt_dc_W]/1000);
    ylabel('Charge controller [kW]');
    legend('PV input','DC output');
    grid on;
    nexttile;
    plot(Time,API15.bat_soh_pct);
    ylabel('SOH [%]');
    grid on;
    savePlot(h,outFolder,'API_Reference',cfg.savePlots);
    h=figure('Name','VRM API | channel coverage');
    tiledlayout(2,1);
    nexttile;
    bar([sum(double(API15.MPPTYieldQualityCode)==[0 1 2 3],1);sum(double(API15.BatteryChargeQualityCode)==[0 1 2 3],1);sum(double(API15.BatteryDischargeQualityCode)==[0 1 2 3],1)],'stacked');
    xticklabels({'Charge controller','Charge','Discharge'});
    ylabel('Intervals');
    legend('Unknown','Returned','Provisional zero','Invalid');
    grid on;
    nexttile;
    plot(Time,double(API15.ReferenceAvailable),Time,double(API15.Complete));
    ylim([-.1 1.1]);
    legend('Reference available','Core complete');
    grid on;
    savePlot(h,outFolder,'API_Quality',cfg.savePlots);
    if ~isempty(graphPlotData)
        h=figure('Name','VRM Graph | physical reference');
        tiledlayout(3,1);
        nexttile;
        plot(graphPlotData.Time,[graphPlotData.mppt_input_W,graphPlotData.mppt_dc_W]/1000);
        ylabel('Charge controller [kW]');
        legend('PV input','DC output');
        grid on;
        nexttile;
        plot(graphPlotData.Time,[graphPlotData.multi_ac_W,graphPlotData.multi_dc_W]/1000);
        ylabel('MultiPlus [kW]');
        legend('AC','DC');
        grid on;
        nexttile;
        plot(graphPlotData.Time,graphPlotData.bat_soc_pct);
        ylabel('SOC [%]');
        grid on;
        savePlot(h,outFolder,'Graph_Physical',cfg.savePlots);
        h=figure('Name','VRM Graph | signed balances');
        tiledlayout(3,1);
        nexttile;
        plot(graphPlotData.Time,graphPlotData.ac_residual_W);
        ylabel('AC residual [W]');
        grid on;
        nexttile;
        plot(graphPlotData.Time,graphPlotData.dc_balance_residual_W);
        ylabel('DC residual [W]');
        grid on;
        nexttile;
        plot(graphPlotData.Time,graphPlotData.dt_s);
        ylabel('Elapsed step [s]');
        grid on;
        savePlot(h,outFolder,'Graph_Balances',cfg.savePlots);
    end
end
if cfg.makePlots && cfg.plotAvailability
    % Use only original numeric statistics. Zero estimates are held separately in API15.
    statsObserved = false(height(Stats15),1);
    for column = 2:width(Stats15)
        statsObserved = statsObserved | isfinite(Stats15{:,column});
    end
    % Only finite primary physical readings create timestamps in the native table.
    nativeMinutes = unique(floor(posixtime(nativeTime)/60));
    nativeMinutes = nativeMinutes(isfinite(nativeMinutes));
    quarterStarts = posixtime(Stats15.Time(statsObserved));
    limits = [start_ms end_ms]/1000;
    if cfg.periodMode == "auto" && ~isempty(nativeMinutes)
        limits = [min(limits(1),60*nativeMinutes(1)), max(limits(2),60*(nativeMinutes(end)+1))];
    end
    nativeStarts = 60*nativeMinutes;
    nativeStarts = nativeStarts(nativeStarts >= limits(1) & nativeStarts < limits(2));
    if isempty(nativeStarts) || isempty(quarterStarts)
        fprintf('Availability comparison skipped: %d observed quarters and %d observed native minutes in the plotting period.\n', ...
            numel(quarterStarts),numel(nativeStarts));
    else
        studyDates = [cfg.studyStartLocal, cfg.studyStartLocal + calyears(1)];
        masterFile = fullfile(projectFolder,cfg.thesisResultsFolder,'AC_PV_synchronization.csv');
        if isfile(masterFile)
            master = readtable(masterFile,'TextType','string');
            [found,idx] = ismember(["PeriodStart","PeriodEndExclusive"],master.Key);
            if all(found)
                studyDates = datetime(master.Value(idx),'ConvertFrom','posixtime','TimeZone','UTC');
            end
        end
        h = plotAvailability(quarterStarts,nativeStarts,limits,nativeSource,studyDates);
        savePlot(h,outFolder,'VRM_Data_Availability',cfg.savePlots);
    end
end
fprintf('VRM unified preprocessing complete. No physical corrections applied.\n');


%% Local functions
function [T,t] = nativeThesisMetrics(M,source,fillAbsentDeltas)
    % The physical table already has one row per distinct native operating time.
    % Use the existing exact-pair flags, including the battery SOC range check.
    t = NaT(0,1,'TimeZone','UTC');
    first = NaT(1,1,'TimeZone','UTC'); last = first;
    pairs = nan(3,1); medianStep = NaN; count = NaN;
    if ~isempty(M)
        names = string(M.Properties.VariableNames);
        assert(ismember("Time",names) && isdatetime(M.Time),'The native MAT needs measurement timestamps.');
        utc = M.Time; utc.TimeZone = 'UTC';
        t = unique(utc(~isnat(utc)));
        if ~isempty(t), first = t(1); last = t(end); count = numel(t); end
        if numel(t)>1, medianStep = median(seconds(diff(t))); end
        flags = ["MPPTPairAvailable","multi_pair_available","BatteryPairAvailable"];
        channels = ["mppt_input_W","mppt_dc_W"; "multi_ac_W","multi_dc_W"; "bat_dc_W","bat_soc_pct"];
        for k = 1:numel(flags)
            if ismember(flags(k),names)
                paired = M.(flags(k))==1;
            elseif all(ismember(channels(k,:),names))
                % Earlier native MATs may contain the quantities without the flags.
                paired = all(isfinite(M{:,channels(k,:)}),2);
                if k==3, paired = paired & M.bat_soc_pct>=0 & M.bat_soc_pct<=100; end
            else
                continue
            end
            pairs(k) = numel(unique(utc(paired & ~isnat(utc))));
        end
    end
    T = table('Size',[0 5],'VariableTypes',{'string','double','string','string','string'}, ...
        'VariableNames',{'Key','Value','Unit','Display','Context'});
    % No native input means availability is unknown for the requested thesis.
    % Zero paired rows, in contrast, is meaningful when a series was imported.
    add("NativeAvailable",double(isfinite(count)),"flag",source);
    add("ProvisionalZerosEnabled",double(fillAbsentDeltas),"flag","Core historical energy channels");
    add("NativeTimestamps",count,"timestamps","Distinct physical measurement times");
    add("NativeMedianSeconds",medianStep,"s","Median spacing between successive physical timestamps");
    add("NativeFirstUTC",posixtime(first),"epoch seconds",dateText(first,"d MMMM yyyy"));
    add("NativeLastUTC",posixtime(last),"epoch seconds",dateText(last,"d MMMM yyyy"));
    add("ControllerPairs",pairs(1),"timestamps","PV input and DC output power");
    add("MultiPlusPairs",pairs(2),"timestamps","Net AC power and DC power");
    add("BatteryPairs",pairs(3),"timestamps","Terminal power and in-range state of charge");
    % Instantaneous timestamps are stored to millisecond precision upstream.
    iso = "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    T.PeriodStartUTC = repmat(dateText(first,iso),height(T),1);
    T.PeriodEndUTCExclusive = repmat(dateText(last+milliseconds(1),iso),height(T),1);
    T.GeneratedUTC = repmat(string(datetime('now','TimeZone','UTC'),iso),height(T),1);

    function add(key,value,unit,context)
        display = "NA";
        if isfinite(value), display = string(sprintf('%.15g',value)); end
        T(end+1,:) = {key,value,unit,display,context};
    end

    function out = dateText(date,format)
        out = "n/a";
        if ~isnat(date), out = string(date,format,"en_US"); end
    end
end

function publishThesisResults(metrics,folder)
    if ~isfolder(folder), mkdir(folder); end
    destination=fullfile(folder,'VRM_API_preprocessing.csv');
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

function folder=selectSource(initial,exportName,force)
    % Select an export directly below #Data_Input/Victron, or an unpacked
    % acquisition placed directly in Victron. Only accept complete file sets.
    assert(isfolder(initial),'Create the project input directory first: %s',initial);
    if force && usejava('desktop')
        suggestion = fullfile(initial,char(exportName));
        if ~isfolder(suggestion), suggestion = initial; end
        folder=uigetdir(suggestion,'Select the completed V6 VRM API export');
        assert(~isequal(folder,0),'Input selection cancelled.');
    elseif strlength(exportName)>0
        assert(~contains(exportName,"/") && ~contains(exportName,"\") && ~any(exportName==[".",".."]), ...
            'cfg.exportName must contain a folder name relative to #Data_Input/Victron.');
        folder=fullfile(initial,char(exportName));
    else
        listing=dir(initial);
        names=string({listing([listing.isdir]).name});
        stamped=~cellfun('isempty',regexp(cellstr(names),'^VRM_API_Export_\d{8}_\d{6}$','once'));
        names=sort(names(stamped),'descend');
        for k=1:numel(names)
            folder=fullfile(initial,char(names(k)));
            if validFolder(folder),return;end
        end
        if validFolder(initial),folder=initial;return;end
        if ~usejava('desktop')
            error('No standard VRM export found in %s. Set cfg.exportName to the export subfolder.',initial);
        end
        folder=uigetdir(initial,'Select VRM API export folder');
        assert(~isequal(folder,0),'Input selection cancelled.');
    end
    [okRoot,rootInfo] = fileattrib(initial);
    [okSource,sourceInfo] = fileattrib(folder);
    assert(okRoot && okSource && (strcmp(rootInfo.Name,sourceInfo.Name) || ...
        startsWith(sourceInfo.Name,[rootInfo.Name filesep],'IgnoreCase',ispc)), ...
        'Choose an export in the current project under #Data_Input/Victron.');
    assert(validFolder(folder), ...
        'Missing VRM_Stats_Raw.csv, VRM_Request_Audit.csv or VRM_Series_Audit.csv in %s.',folder);
end
function yes=validFolder(folder)
    yes=isfolder(folder)&&isfile(fullfile(folder,'VRM_Graph_Raw.csv'))&&isfile(fullfile(folder,'VRM_Stats_Raw.csv'))&&isfile(fullfile(folder,'VRM_Request_Audit.csv'))&&isfile(fullfile(folder,'VRM_Series_Audit.csv'));
end
function T=readTextCSV(file,selected,lines)
    [fid,msg]=fopen(file,'rt','n','UTF-8'); assert(fid>=0,'Cannot open %s: %s',file,msg);
    cleaner=onCleanup(@()fclose(fid)); header=fgetl(fid); assert(ischar(header),'Empty CSV: %s',file);
    names=strsplit(strrep(strrep(header,char(65279),''),'"',''),',','CollapseDelimiters',false);
    firstData=fgetl(fid);
    clear cleaner
    if ~ischar(firstData)
        if nargin>1, names=selected; end
        T=array2table(strings(0,numel(names)),'VariableNames',names); return
    end
    opts=delimitedTextImportOptions('NumVariables',numel(names)); opts.DataLines=[2 Inf]; opts.Delimiter=',';
    if nargin>=3, opts.DataLines=lines; end
    opts.VariableNames=names; opts.VariableTypes=repmat({'string'},1,numel(names));
    opts.ExtraColumnsRule='error'; opts.EmptyLineRule='skip'; opts=setvaropts(opts,names,'QuoteRule','remove');
    if nargin>1
        assert(all(ismember(selected,names)),'Unexpected CSV columns in %s.',file);
        opts.SelectedVariableNames=selected;
    end
    T=readtable(file,opts);
    for j=1:width(T), f=T.Properties.VariableNames{j}; x=T.(f); x(ismissing(x))=""; T.(f)=x; end
end
function ms=toEpochBoundary(s)
    withTime = contains(s,"T");
    d = NaT(size(s,1),size(s,2),'TimeZone','UTC');
    d(~withTime) = datetime(s(~withTime),'InputFormat','yyyy-MM-dd','TimeZone','UTC');
    d(withTime) = datetime(s(withTime),'InputFormat',"yyyy-MM-dd'T'HH:mm:ss'Z'",'TimeZone','UTC');
    ms = round(posixtime(d)*1000);
end
function t=asTime(ms)
    t=datetime(ms/1000,'ConvertFrom','posixtime','TimeZone','UTC');
end
function T=appendTable(T,A)
    if width(T)==0, T=A; elseif width(A)>0, T=[T;A]; end
end
function [R,A,invalid]=readRaw(file,W,kind,lines)
    % Reconcile row counts with the acquisition manifest before excluding invalid rows.
    fields={'Timestamp_ms','Kind','Interval','Group','Code','Instance','Value','Min','Max','SeriesPath','JSONFile'};
    if kind=="Graph", fields=[fields,{'Description','Format'}]; end
    if nargin<4, lines=[2 Inf]; end
    R=readTextCSV(file,fields,lines); R.Timestamp_ms=str2double(R.Timestamp_ms);
    [ok,ix]=ismember(R.JSONFile,W.JSONFile); assert(all(ok),'Raw rows reference unknown JSON response.');
    assert(all(R.Kind==kind & R.Kind==W.Kind(ix) & R.Group==W.Group(ix) & R.Interval==W.Interval(ix)),'Raw/request group mismatch.');
    a=W(W.Kind==kind,:); rows=accumarray(ix,ones(size(ix)),[height(W) 1]);
    A=a(:,{'Group','Interval','JSONFile','Status','Rows'}); A.ImportedRows=rows(W.Kind==kind); A.CountMismatch=A.Rows~=A.ImportedRows;
    bad=~isfinite(R.Timestamp_ms)|R.Timestamp_ms~=round(R.Timestamp_ms)|R.Timestamp_ms<W.Start_ms(ix)|R.Timestamp_ms>=W.End_ms(ix)|W.Status(ix)~="Returned";
    bad=bad|(R.Interval=="15mins"&mod(R.Timestamp_ms,900000)~=0)|(R.Interval=="hours"&mod(R.Timestamp_ms,3600000)~=0);
    invalid=R(bad,:); R=R(~bad,:);
end
function f=channelName(g,c,i)
    f=string(g)+"_"+string(c);
    if strlength(string(i))>0, f=f+"_i"+string(i); end
    f=string(matlab.lang.makeValidName(char(f)));
end
function [V,Vmin,Vmax,P,C,W,M,D]=pivotNumeric(R,S,q,windows)
    % Align each device channel independently. Preserve presence, conflict and window masks.
    Time=asTime(q); n=numel(q); V=table(Time); Vmin=V; Vmax=V; P=V; C=V; W=V;
    M=table('Size',[0 12],'VariableTypes',{'string','string','string','string','double','double','double','double','datetime','datetime','string','string'},'VariableNames',{'Group','Code','Instance','Column','RawRows','ReturnedBins','NumericBins','ConflictBins','FirstUTC','LastUTC','Description','Format'});
    M.FirstUTC=NaT(0,1,'TimeZone','UTC'); M.LastUTC=NaT(0,1,'TimeZone','UTC');
    D=table(); if isempty(R), return; end
    instanceKey=R.Instance; instanceKey(instanceKey=="")="__ungrouped__";
    [group,G,K,I]=findgroups(R.Group,R.Code,instanceKey); I(I=="__ungrouped__")="";
    assert(all(isfinite(group)),'Missing channel identity.');
    [~,order]=sort(group); counts=accumarray(group,1); offset=[0;cumsum(counts)];
    [ok,gridIndex]=ismember(R.Timestamp_ms,q); assert(all(ok),'Record not on alignment grid.');
    vals=str2double(R.Value); mins=str2double(R.Min); maxs=str2double(R.Max);
    vals(~isfinite(vals))=NaN; mins(~isfinite(mins))=NaN; maxs(~isfinite(maxs))=NaN;
    for j=1:numel(G)
        ids=order(offset(j)+1:offset(j+1)); idx=gridIndex(ids);
        [u,first,gi]=unique(idx); chosen=ids(first); dcount=accumarray(gi,1);
        x=nan(n,1); mn=x; mx=x; pres=false(n,1); conflict=pres; win=pres;
        x(u)=vals(chosen); mn(u)=mins(chosen); mx(u)=maxs(chosen); pres(u)=true;
        for k=find(dcount>1)'
            rr=ids(gi==k); base=rr(1);
            % Exact repeated numeric or text values (including missing) may collapse.
            sameVal=all(R.Value(rr)==R.Value(base)) || (all(isfinite(vals(rr)))&&all(vals(rr)==vals(base)));
            sameMin=all(R.Min(rr)==R.Min(base)) || (all(isfinite(mins(rr)))&&all(mins(rr)==mins(base)));
            sameMax=all(R.Max(rr)==R.Max(base)) || (all(isfinite(maxs(rr)))&&all(maxs(rr)==maxs(base)));
            bad=~(sameVal&&sameMin&&sameMax); t=u(k);
            if bad, x(t)=NaN; mn(t)=NaN; mx(t)=NaN; conflict(t)=true; end
            D=appendTable(D,table(G(j),K(j),I(j),Time(t),numel(rr),bad,strjoin(unique(R.JSONFile(rr)),";"),'VariableNames',{'Group','Code','Instance','Time','Rows','Conflict','JSONFiles'})); %#ok<AGROW>
        end
        f=channelName(G(j),K(j),I(j));
        assert(~ismember(f,string(V.Properties.VariableNames)),'Channel name collision for %s.',char(f));
        V.(f)=x; Vmin.(f)=mn; Vmax.(f)=mx; P.(f)=pres; C.(f)=conflict;
        if windows
            a=S.Group==G(j)&S.Code==K(j)&S.Instance==I(j)&S.Status=="Returned"&S.NumericRows>0&S.DuplicateRows==0&S.OutsideWindow==0&S.OffGrid==0;
            for k=find(a)', win(q>=S.Start_ms(k)&q<S.End_ms(k))=true; end
        end
        W.(f)=win; firstT=NaT(1,1,'TimeZone','UTC'); lastT=firstT;
        if any(pres), firstT=Time(find(pres,1)); lastT=Time(find(pres,1,'last')); end
        desc=""; fmt="";
        if ismember('Description',R.Properties.VariableNames)
            dd=unique(R.Description(ids)); dd=dd(dd~=""); ff=unique(R.Format(ids)); ff=ff(ff~="");
            if ~isempty(dd), desc=strjoin(dd,"; "); end
            if ~isempty(ff), fmt=strjoin(ff,"; "); end
        end
        M=appendTable(M,table(G(j),K(j),I(j),f,numel(ids),nnz(pres),nnz(isfinite(x)),nnz(conflict),firstT,lastT,desc,fmt,'VariableNames',{'Group','Code','Instance','Column','RawRows','ReturnedBins','NumericBins','ConflictBins','FirstUTC','LastUTC','Description','Format'})); %#ok<AGROW>
    end
end

function M=annotateStats(M)
    % Embedded metadata from the installation attribute catalogue.
    % Unknown/new attributes remain blank, rather than inferring units.
    catalog={ ...
        'Allocations','Bc','Battery to consumers','%.2F kWh'; ...
        'Allocations','Pc','PV to consumers','%.2F kWh'; ...
        'Allocations','Pb','PV to battery','%.2F kWh'; ...
        'Allocations','Gc','Grid to consumers','%.2F kWh'; ...
        'Allocations','Pg','PV to grid','%.2F kWh'; ...
        'Allocations','Bg','Battery to grid','%.2F kWh'; ...
        'Allocations','Gb','Grid to battery','%.2F kWh'; ...
        'Battery','H22','Charged Energy','%.2F kWh'; ...
        'Battery','H21','Discharged Energy','%.2F kWh'; ...
        'Battery','SOC','State of charge','%.1F %%'; ...
        'Battery','SOH','State of health','%.1F %%'; ...
        'Battery','ca','Capacity','%.1F Ah'; ...
        'Battery','V','Voltage','%.2F V'; ...
        'Battery','I','Current','%.2F A'; ...
        'Battery','BT','Battery temperature','%.0F °C'; ...
        'Battery','mcc','CCL - Charge Current Limit','%.1F A'; ...
        'Battery','mdc','DCL - Discharge Current Limit','%.1F A'; ...
        'Battery','McV','Maximum cell voltage','%.2F V'; ...
        'Battery','mcV','Minimum cell voltage','%.2F V'; ...
        'Battery','dH22','Charged Energy delta','%.2F kWh'; ...
        'Battery','dH21','Discharged Energy delta','%.2F kWh'; ...
        'Battery','CE','Consumed Amphours','%.2F Ah'; ...
        'ESSSettings','ssl','Active SOC Limit','%.0F %%'; ...
        'ESSSettings','H4as','ESS battery life SOC limit','%.1F %%'; ...
        'ESSSettings','H4bs','ESS battery life state','%s'; ...
        'ESSSettings','H4sp','Grid setpoint','%.0F W'; ...
        'ESSSettings','bs','Battery SOC','%.1F %%'; ...
        'ESSSettings','H4ms','ESS Minimum SOC (unless grid fails)','%.1F %%'; ...
        'ESSSettings','H4of','Feed excess DC-coupled PV into the grid','%s'; ...
        'ESSSettings','H4pf','Feed AC-coupled PV into the grid','%s'; ...
        'ESSSettings','v','Fw Version','%s'; ...
        'ESSSettings','sl','VRM Log interval','%d s'; ...
        'EnergyCore','SOC','State of charge','%.1F %%'; ...
        'EnergyCore','bs','Battery SOC','%.1F %%'; ...
        'EnergyCore','dH21','Discharged Energy delta','%.2F kWh'; ...
        'EnergyCore','dYU','User yield delta','%.2F kWh'; ...
        'EnergyCore','dH22','Charged Energy delta','%.2F kWh'; ...
        'EnergyCore','t1','Energy AcIn1 to Inverter','%.2F kWh'; ...
        'EnergyCore','t3','Energy ACIn1 to AcOut','%.2F kWh'; ...
        'EnergyCore','t5','Energy Inverter to AcIn1','%.2F kWh'; ...
        'EnergyCore','t7','Energy AcOut to AcIn1','%.2F kWh'; ...
        'GridCounters','gf','Grid Total Energy from net','%.2F kWh'; ...
        'GridCounters','gr','Grid Total Energy to net','%.2F kWh'; ...
        'GridCounters','g1f','Grid L1 - Energy from net','%.2F kWh'; ...
        'GridCounters','g1r','Grid L1 - Energy to net','%.2F kWh'; ...
        'GridCounters','g2f','Grid L2 - Energy from net','%.2F kWh'; ...
        'GridCounters','g2r','Grid L2 - Energy to net','%.2F kWh'; ...
        'GridCounters','g3f','Grid L3 - Energy from net','%.2F kWh'; ...
        'GridCounters','g3r','Grid L3 - Energy to net','%.2F kWh'; ...
        'GridDeltaInstances','dgs','Grid Energy to net delta','%.2F kWh'; ...
        'GridDeltaInstances','dgb','Grid Energy from net delta','%.2F kWh'; ...
        'LoadConsumption','consumption','Reported total AC consumption','W (statistics)'; ...
        'LoadPhases','o1','AC Consumption on Output L1','%.0F W'; ...
        'LoadPhases','o2','AC Consumption on Output L2','%.0F W'; ...
        'LoadPhases','o3','AC Consumption on Output L3','%.0F W'; ...
        'LoadPhases','a1','AC Consumption L1','%.0F W'; ...
        'LoadPhases','a2','AC Consumption L2','%.0F W'; ...
        'LoadPhases','a3','AC Consumption L3','%.0F W'; ...
        'MPPT','YU','User yield','%.2F kWh'; ...
        'MPPT','YT','Yield today','%.2F kWh'; ...
        'MPPT','YY','Yield yesterday','%.2F kWh'; ...
        'MPPT','PVP','PV power','%d W'; ...
        'MPPT','ScW','Battery watts','%.0F W'; ...
        'MPPT','ScV','Voltage','%.1F V'; ...
        'MPPT','ScI','Current','%.1F A'; ...
        'MPPT','PVP0','PV power on tracker 1','%d W'; ...
        'MPPT','PVP1','PV power on tracker 2','%d W'; ...
        'MPPT','PVP2','PV power on tracker 3','%d W'; ...
        'MPPT','PVP3','PV power on tracker 4','%d W'; ...
        'MPPT','dYU','User yield delta','%.2F kWh'; ...
        'MultiEnergy','t1','Energy AcIn1 to Inverter','%.2F kWh'; ...
        'MultiEnergy','t2','Energy ACIn2 to Inverter','%.2F kWh'; ...
        'MultiEnergy','t3','Energy ACIn1 to AcOut','%.2F kWh'; ...
        'MultiEnergy','t4','Energy ACIn2 to AcOut','%.2F kWh'; ...
        'MultiEnergy','t5','Energy Inverter to AcIn1','%.2F kWh'; ...
        'MultiEnergy','t6','Energy Inverter to AcIn2','%.2F kWh'; ...
        'MultiEnergy','t7','Energy AcOut to AcIn1','%.2F kWh'; ...
        'MultiEnergy','t8','Energy AcOut to AcIn2','%.2F kWh'; ...
        'MultiEnergy','t9','Inverter To AcOut','%.2F kWh'; ...
        'MultiEnergy','t10','AcOut to Inverter','%.2F kWh'; ...
        'MultiPower','IP1','Input power 1','%.0F W'; ...
        'MultiPower','IP2','Input power 2','%.0F W'; ...
        'MultiPower','IP3','Input power 3','%.0F W'; ...
        'MultiPower','OP1','Output power 1','%.0F W'; ...
        'MultiPower','OP2','Output power 2','%.0F W'; ...
        'MultiPower','OP3','Output power 3','%.0F W'; ...
        'MultiPower','CV','Voltage','%.2F V'; ...
        'MultiPower','CI','Current','%.1F A'; ...
        'PVCounterInstances','pf','Total Energy forward','%.2F kWh'; ...
        'PVCounterInstances','pE1','L1 Energy','%.2F kWh'; ...
        'PVCounterInstances','pE2','L2 Energy','%.2F kWh'; ...
        'PVCounterInstances','pE3','L3 Energy','%.2F kWh'; ...
        'PVDeltaInstances','dpE','Energy delta','%.2F kWh'; ...
        'PVPowerInstances','pP1','L1 Power','%.0F W'; ...
        'PVPowerInstances','pP2','L2 Power','%.0F W'; ...
        'PVPowerInstances','pP3','L3 Power','%.0F W'; ...
        'SystemPower','g1','Grid L1','%.0F W'; ...
        'SystemPower','g2','Grid L2','%.0F W'; ...
        'SystemPower','g3','Grid L3','%.0F W'; ...
        'SystemPower','Pi','PV - AC-coupled on input L1','%.0F W'; ...
        'SystemPower','Pi2','PV - AC-coupled on input L2','%.0F W'; ...
        'SystemPower','Pi3','PV - AC-coupled on input L3','%.0F W'; ...
        'SystemPower','P','PV - AC-coupled on output L1','%.0F W'; ...
        'SystemPower','P2','PV - AC-coupled on output L2','%.0F W'; ...
        'SystemPower','P3','PV - AC-coupled on output L3','%.0F W'; ...
        'SystemPower','Pdc','PV - DC-coupled','%.0F W'; ...
        'SystemPower','bp','Battery Power','%.0F W'; ...
        'SystemPower','vp','VE.Bus charge power','%.0F W'; ...
    };
    if isempty(M), return; end
    key=string(catalog(:,1))+"|"+string(catalog(:,2));
    [ok,ix]=ismember(M.Group+"|"+M.Code,key);
    M.Description(ok)=string(catalog(ix(ok),3)); M.Format(ok)=string(catalog(ix(ok),4));
end
function x=channel(T,g,c,i)
    f=channelName(g,c,i); x=nan(height(T),1);
    if ismember(f,string(T.Properties.VariableNames)), x=T.(f); end
end
function x=channelFlag(T,g,c,i)
    f=channelName(g,c,i); x=false(height(T),1);
    if ismember(f,string(T.Properties.VariableNames)), x=T.(f); end
end
function [x,mn,mx,both]=socChannels(T,Tmin,Tmax)
    x=channel(T,"EnergyCore","SOC",""); y=channel(T,"EnergyCore","bs","");
    mn=channel(Tmin,"EnergyCore","SOC",""); mx=channel(Tmax,"EnergyCore","SOC","");
    both=isfinite(x)&x>=0&x<=100&isfinite(y)&y>=0&y<=100;
end
function [raw,x,qual,win]=deltaCandidate(V,P,C,W,g,c,i,soc,fill,restrict)
    % Keep raw evidence and derived candidates separate. Only eligible absent bins become zero.
    raw=channel(V,g,c,i); present=channelFlag(P,g,c,i); conflict=channelFlag(C,g,c,i);
    win=channelFlag(W,g,c,i); valid=isfinite(raw)&raw>=0&~conflict;
    qual=zeros(height(V),1,'uint8'); qual(valid)=1; qual(present&~valid)=3;
    assumed=fill&~present&~conflict&win&soc;
    if restrict
        idx=find(valid); inside=false(height(V),1);
        if ~isempty(idx), inside(idx(1):idx(end))=true; end
        assumed=assumed&inside;
    end
    qual(assumed)=2; x=raw; x(~valid)=NaN; x(assumed)=0;
end
function T=qualityRows(name,x,qual)
    k=(0:3)'; lab=["Unknown";"Returned delta";"Provisional zero";"Invalid/conflict"];
    counts=zeros(4,1); e=nan(4,1);
    for j=1:4, m=qual==k(j); counts(j)=nnz(m); e(j)=sumKnown(x(m)); end
    T=table(repmat(string(name),4,1),k,lab,counts,e,'VariableNames',{'Channel','QualityCode','Description','Intervals','KnownEnergy_kWh'});
end
function T=periodReport(A,period,cfg)
    % Group by local calendar boundaries so daylight-saving days have the correct bin count.
    local=A.Time; local.TimeZone=cfg.localZone; [start,~,g]=unique(dateshift(local,'start',period));
    if strcmp(period,'day'), finish=start+caldays(1); else, finish=start+calmonths(1); end
    n=numel(start); expected=round(seconds(finish-start)/900); available=accumarray(g,1,[n 1]);
    complete=accumarray(g,double(A.Complete),[n 1]);
    T=table(start,expected,available,complete,100*complete./expected,complete==expected,'VariableNames',{'PeriodStartLocal','ExpectedBins','AvailableBins','CompleteBins','Coverage_pct','FullPeriod'});
    T.ProvisionalZeroBins=accumarray(g,double(A.AnyProvisionalZero),[n 1]);
    fields={'mppt_yield_kWh','bat_charge_kWh','bat_discharge_kWh','bat_net_kWh','vrm_load_kWh','mppt_input_kWh','mppt_dc_kWh','vrm_load_allocation_kWh'};
    names={'MPPTYield_kWh','BatteryCharge_kWh','BatteryDischarge_kWh','BatteryNet_kWh','VRMLoad_kWh','MPPTInput_kWh','MPPTDC_kWh','VRMAllocationLoad_kWh'};
    for j=1:numel(fields)
        x=A.(fields{j}); valid=isfinite(x); count=accumarray(g,double(valid),[n 1]); x(~valid)=0;
        y=accumarray(g,x,[n 1]); y(count==0)=NaN; T.(names{j})=y; T.(string(names{j})+"_ValidBins")=count;
    end
    x=A.SOC_pct; valid=isfinite(x)&x>=0&x<=100; x(~valid)=0;
    count=accumarray(g,double(valid),[n 1]); T.SOCMean_pct=accumarray(g,x,[n 1])./count; T.SOCValidBins=count;
end
function x=sumKnown(x)
    x=x(isfinite(x)); if isempty(x), x=NaN; else, x=sum(x); end
end
function T=utcText(T)
    % Serialize timestamps for CSV; retain the UTC offset on local reporting periods.
    for j=1:width(T)
        f=T.Properties.VariableNames{j};
        if isdatetime(T.(f))
            x=T.(f); if strcmp(f,'PeriodStartLocal'), x.Format="yyyy-MM-dd'T'HH:mm:ssXXX";
            else, x.TimeZone='UTC'; x.Format="yyyy-MM-dd'T'HH:mm:ss.SSS'Z'"; end
            T.(f)=string(x);
        end
    end
end
function h = plotAvailability(quarterStarts,nativeStarts,limits,nativeSource,studyDates)
    % Represent each UTC quarter or minute as [start,end). Draw adjacent bins
    % as a single rectangle; real gaps retain their full width on the time axis.
    h = figure('Name','VRM data availability','Color','w');
    ax = axes('Parent',h,'Units','normalized','Position',[0.13 0.21 0.82 0.52]);
    hold(ax,'on');
    dayZero = datenum(1970,1,1);
    dayLimits = dayZero + limits/86400;
    starts = {nativeStarts,quarterStarts};
    widths = [60 900];
    colours = [0.09 0.48 0.43; 0.16 0.37 0.61];
    for row = 1:2
        y = row + [-0.11; -0.11; 0.11; 0.11];
        patch(ax,dayLimits([1 2 2 1]).',y,[0.90 0.92 0.93],'EdgeColor','none');
        t = starts{row};
        if isempty(t), continue; end
        breaks = find(diff(t) > widths(row));
        left = t([1; breaks+1]);
        right = t([breaks; numel(t)]) + widths(row);
        x = dayZero + [left right right left].'/86400;
        patch(ax,x,repmat(y,1,numel(left)),colours(row,:),'EdgeColor','none');
    end
    xlim(ax,dayLimits);
    ylim(ax,[0.45 2.55]);
    yticks(ax,[1 2]);
    yticklabels(ax,{'Native (~1 min)','15-min statistics'});
    ax.FontSize = 12;
    ax.XGrid = 'on';
    ax.Layer = 'top';
    % Use explicit ticks: automatic datetick can label a whole year only once.
    first = datetime(limits(1),'ConvertFrom','posixtime','TimeZone','UTC');
    last = datetime(limits(2),'ConvertFrom','posixtime','TimeZone','UTC');
    if days(last-first) > 60
        firstTick = dateshift(first,'start','month');
        if firstTick < first, firstTick = firstTick + calmonths(1); end
        monthsShown = 12*(year(last)-year(firstTick)) + month(last)-month(firstTick)+1;
        ticks = firstTick:calmonths(max(1,ceil(monthsShown/9))):last;
        ticks.Format = 'MMM yyyy';
    else
        ticks = datetime(linspace(limits(1),limits(2),5),'ConvertFrom','posixtime','TimeZone','UTC');
        if days(last-first) > 3, ticks.Format = 'dd MMM'; else, ticks.Format = 'dd MMM HH:mm'; end
    end
    xticks(ax,dayZero+posixtime(ticks)/86400);
    xticklabels(ax,cellstr(string(ticks)));
    title(ax,'VRM data availability');
    nativeRange = datetime([nativeStarts(1) nativeStarts(end)],'ConvertFrom','posixtime','TimeZone','UTC');
    nativeRange.Format = 'dd MMM yyyy';
    subtitle(ax,sprintf('Native measurements from %s to %s (%s)', ...
        char(nativeRange(1)),char(nativeRange(2)),nativeSource));
    xlabel(ax,'Time (UTC)');
    % Study-year boundaries are local midnights, shown on the same UTC axis.
    markerNames = {'Study year begins','Study year ends'};
    for k = 1:numel(studyDates)
        boundary = posixtime(studyDates(k));
        if boundary > limits(1) && boundary < limits(2)
            xline(ax,dayZero+boundary/86400,'--',markerNames{k}, ...
                'LabelOrientation','horizontal','LabelVerticalAlignment','top', ...
                'Color',[0.35 0.38 0.40],'FontSize',10);
        end
    end
end

function savePlot(h,folder,name,enabled)
    % Size before layout and export so PNG and editable FIG use the same canvas.
    set(h,'Units','pixels','Position',[40 40 1600 900],'Color','w');
    set(findall(h,'Type','legend'),'FontSize',9);
    drawnow;
    if enabled
        savefig(h,fullfile(folder,[name '.fig']));
        set(h,'PaperUnits','inches','PaperPosition',[0 0 12.8 7.2]);
        print(h,fullfile(folder,[name '.png']),'-dpng','-r200');
    end
end


function [M,Map,Coverage,Summary,Cadence,Balance]=preparePhysicalGraph(G,CM,cfg)
% Exact, case-sensitive mapping; never select an ambiguous device instance.
% The physical timeline excludes timestamps containing only sparse counters/SOC.
% Every native record remains available in APIHighRes, including off-grid counters.
Spec=[ ...
    "GraphMPPT", "PVP", "mppt_input_W", "1"; ...
    "GraphMPPT", "ScW", "mppt_dc_W", "1"; ...
    "GraphMPPT", "ScV", "mppt_V", "0"; ...
    "GraphMPPT", "ScI", "mppt_A", "0"; ...
    "GraphMPPT", "YU", "mppt_yield_counter_kWh", "0"; ...
    "GraphMPPT", "YT", "mppt_yield_today_kWh", "0"; ...
    "GraphMPPT", "YY", "mppt_yield_yesterday_kWh", "0"; ...
    "GraphMPPT", "PVP0", "mppt_tracker1_W", "0"; ...
    "GraphMPPT", "PVV0", "mppt_tracker1_V", "0"; ...
    "GraphMPPT", "PVP1", "mppt_tracker2_W", "0"; ...
    "GraphMPPT", "PVV1", "mppt_tracker2_V", "0"; ...
    "GraphMPPT", "PVP2", "mppt_tracker3_W", "0"; ...
    "GraphMPPT", "PVV2", "mppt_tracker3_V", "0"; ...
    "GraphMPPT", "PVP3", "mppt_tracker4_W", "0"; ...
    "GraphMPPT", "PVV3", "mppt_tracker4_V", "0"; ...
    "GraphMulti", "CV", "multi_V", "1"; ...
    "GraphMulti", "CI", "multi_A", "1"; ...
    "GraphMulti", "S", "multi_state", "0"; ...
    "GraphMulti", "IP1", "multi_in1_W", "1"; ...
    "GraphMulti", "OP1", "multi_out1_W", "1"; ...
    "GraphMulti", "IP2", "multi_in2_W", "1"; ...
    "GraphMulti", "OP2", "multi_out2_W", "1"; ...
    "GraphMulti", "IP3", "multi_in3_W", "1"; ...
    "GraphMulti", "OP3", "multi_out3_W", "1"; ...
    "GraphMulti", "t1", "Multi_t1_kWh", "0"; ...
    "GraphMulti", "t3", "Multi_t3_kWh", "0"; ...
    "GraphMulti", "t5", "Multi_t5_kWh", "0"; ...
    "GraphMulti", "t7", "Multi_t7_kWh", "0"; ...
    "GraphMulti", "t9", "Multi_t9_kWh", "0"; ...
    "GraphMulti", "t10", "Multi_t10_kWh", "0"; ...
    "GraphBattery", "V", "bat_V", "1"; ...
    "GraphBattery", "I", "bat_A", "1"; ...
    "GraphBattery", "SOC", "bat_soc_pct", "0"; ...
    "GraphBattery", "SOH", "bat_soh_pct", "0"; ...
    "GraphBattery", "BT", "bat_temp_C", "0"; ...
    "GraphBattery", "H21", "bat_discharged_kWh", "0"; ...
    "GraphBattery", "H22", "bat_charged_kWh", "0"; ...
    "GraphBattery", "ca", "bat_capacity_Ah", "0"; ...
    "GraphBattery", "McV", "bat_cell_max_V", "0"; ...
    "GraphBattery", "mcV", "bat_cell_min_V", "0"; ...
    "GraphBattery", "McT", "bat_cell_max_temp_C", "0"; ...
    "GraphBattery", "mcT", "bat_cell_min_temp_C", "0"; ...
    "GraphBattery", "mcc", "bat_limit_charge_A", "0"; ...
    "GraphBattery", "mdc", "bat_limit_discharge_A", "0"; ...
    "GraphBattery", "mvc", "bat_limit_charge_V", "0"; ...
    "GraphSystem", "g1", "grid1_W", "1"; ...
    "GraphSystem", "a1", "load1_W", "1"; ...
    "GraphSystem", "o1", "load_out1_W", "1"; ...
    "GraphSystem", "Pi", "pv_in1_W", "1"; ...
    "GraphSystem", "P", "pv_out1_W", "1"; ...
    "GraphSystem", "g2", "grid2_W", "1"; ...
    "GraphSystem", "a2", "load2_W", "1"; ...
    "GraphSystem", "o2", "load_out2_W", "1"; ...
    "GraphSystem", "Pi2", "pv_in2_W", "1"; ...
    "GraphSystem", "P2", "pv_out2_W", "1"; ...
    "GraphSystem", "g3", "grid3_W", "1"; ...
    "GraphSystem", "a3", "load3_W", "1"; ...
    "GraphSystem", "o3", "load_out3_W", "1"; ...
    "GraphSystem", "Pi3", "pv_in3_W", "1"; ...
    "GraphSystem", "P3", "pv_out3_W", "1"; ...
    "GraphSystem", "Pdc", "mppt_system_reported_W", "0"; ...
    "GraphSystem", "bp", "bat_system_reported_W", "0"; ...
    "GraphSystem", "bs", "system_soc_pct", "0"; ...
    "GraphSystem", "vp", "multi_vebus_reported_W", "0"];
Map=array2table(Spec,'VariableNames',{'Group','Code','Channel','TimelineAnchor'});
Map.TimelineAnchor=Map.TimelineAnchor=="1";
N=height(Map); Map.Column=strings(N,1); Map.Instance=strings(N,1);
Map.Status=repmat("Missing",N,1); Map.NativeFinite=zeros(N,1); Map.MappedFinite=zeros(N,1);
Map.NativeOnlyFinite=zeros(N,1); q=zeros(0,1); nativeT=cell(N,1); nativeX=cell(N,1);
for j=1:N
    ix=find(CM.Group==Map.Group(j)&CM.Code==Map.Code(j));
    if numel(ix)>1
        Map.Status(j)="Ambiguous instance";
        warning('Ambiguous Graph channel %s/%s; not mapped.',char(Map.Group(j)),char(Map.Code(j))); continue
    elseif isempty(ix), continue
    end
    Map.Column(j)=CM.Column(ix); Map.Instance(j)=CM.Instance(ix);
    T=G.(Map.Group(j)).Values;
    nativeT{j}=round(posixtime(T.Time)*1000); nativeX{j}=T.(Map.Column(j));
    assert(numel(unique(nativeT{j}))==height(T),'Duplicate native Graph timestamps.');
    m=isfinite(nativeX{j}); Map.NativeFinite(j)=nnz(m); Map.Status(j)="Mapped";
    if Map.TimelineAnchor(j), q=union(q,nativeT{j}(m)); end
end
Cadence=table(); groups=fieldnames(G);
for j=1:numel(groups)
    t=G.(groups{j}).Values.Time; d=seconds(diff(t));
    if isempty(t), continue; end
    maxd=NaN; if ~isempty(d), maxd=max(d); end
    Cadence=appendTable(Cadence,table(string(groups{j}),height(G.(groups{j}).Values),t(1),t(end),median(d,'omitnan'),nnz(d<30),nnz(d>90),maxd,'VariableNames',{'Group','Rows','FirstUTC','LastUTC','MedianStep_s','ShortSteps','LongSteps','MaxStep_s'}));
end
M=table(); Coverage=table(); Summary=table(); Balance=table();
if isempty(q), return; end
Time=asTime(q); M=table(Time); n=numel(q);
for j=1:N
    x=nan(n,1);
    if Map.Status(j)=="Mapped"
        [ok,idx]=ismember(nativeT{j},q); x(idx(ok))=nativeX{j}(ok);
        Map.MappedFinite(j)=nnz(isfinite(x)); Map.NativeOnlyFinite(j)=Map.NativeFinite(j)-Map.MappedFinite(j);
    end
    M.(Map.Channel(j))=x;
end
% This channel is not provided by the selected Graph groups. No forward fill from 15-min statistics.
M.ess_soc_limit_pct=nan(n,1);
M.dt_s=[NaN;seconds(diff(Time))]; M.gap_gt90s=M.dt_s>90;
M.short_lt30s=M.dt_s>0&M.dt_s<30; M.duplicate_or_reverse=M.dt_s<=0;
M.ValidTimeStep=M.dt_s>=cfg.graphDtValid_s(1)&M.dt_s<=cfg.graphDtValid_s(2);
M.DSTAmbiguous=false(n,1); % source timestamps already UTC
M.soc_outside_range=M.bat_soc_pct<0|M.bat_soc_pct>100;
for name=["bat_charged_kWh","bat_discharged_kWh","mppt_yield_counter_kWh"]
    v=M.(name); ix=find(isfinite(v)); flag=false(n,1); flag(ix(2:end))=diff(v(ix))<0;
    M.(name+"_decrease")=flag; % projection only; native counter records authoritative
end
gridPhase=M{:,"grid"+string(1:3)+"_W"};
pvInPhase=M{:,"pv_in"+string(1:3)+"_W"};
pvOutPhase=M{:,"pv_out"+string(1:3)+"_W"};
multiInPhase=M{:,"multi_in"+string(1:3)+"_W"};
multiOutPhase=M{:,"multi_out"+string(1:3)+"_W"};
loadPhase=M{:,"load"+string(1:3)+"_W"};
M.grid_W=sum(gridPhase,2);
M.load_W=sum(loadPhase,2);
M.multi_ac_in_W=sum(multiInPhase,2);
M.multi_ac_out_W=sum(multiOutPhase,2);
M.multi_ac_W=M.multi_ac_in_W-M.multi_ac_out_W;
M.multi_dc_W=M.multi_V.*M.multi_A;
M.bat_dc_W=M.bat_V.*M.bat_A;
M.pv_ac_in_W=sum(pvInPhase,2);
M.pv_ac_out_W=sum(pvOutPhase,2);
M.pv_ac_W=M.pv_ac_in_W+M.pv_ac_out_W;
M.pv_total_W=M.pv_ac_W+M.mppt_dc_W;
M.multi_loss_W=M.multi_ac_W-M.multi_dc_W;
M.mppt_loss_W=M.mppt_input_W-M.mppt_dc_W;
M.multi_dc_reconstructed_W=M.bat_dc_W-M.mppt_dc_W;
M.multi_loss_reconstructed_W=M.multi_ac_W-M.multi_dc_reconstructed_W;
M.ac_residual_W=M.grid_W+M.pv_ac_W-M.load_W-M.multi_ac_W;
M.dc_balance_residual_W=M.multi_dc_W+M.mppt_dc_W-M.bat_dc_W;
M.dc_residual_W=-M.dc_balance_residual_W; % legacy sign
M.system_residual_W=M.ac_residual_W+M.dc_balance_residual_W;
Pphase=multiInPhase-multiOutPhase;
M.multi_ac_gross_W=sum(abs(Pphase),2);
M.multi_ac_net_W=sum(Pphase,2);
M.multi_ac_cancellation_W=M.multi_ac_gross_W-abs(M.multi_ac_net_W);
loadInRaw=gridPhase+pvInPhase-multiInPhase;
loadOutRaw=multiOutPhase+pvOutPhase;
loadInClipped=max(loadInRaw,0); loadInClipped(~isfinite(loadInRaw))=NaN;
loadOutClipped=max(loadOutRaw,0); loadOutClipped(~isfinite(loadOutRaw))=NaN;
M.load_reconstructed_W=sum(loadInRaw+loadOutRaw,2);
M.load_clipped_W=sum(loadInClipped+loadOutClipped,2);
M.MPPTPairAvailable=isfinite(M.mppt_input_W)&isfinite(M.mppt_dc_W);
M.multi_pair_available=isfinite(M.multi_ac_W)&isfinite(M.multi_dc_W);
M.BatteryPairAvailable=isfinite(M.bat_dc_W)&isfinite(M.bat_soc_pct)&~M.soc_outside_range;
stable=M.ValidTimeStep & abs([NaN;diff(M.multi_ac_W)])<cfg.graphStableStep_W & ...
    abs([NaN;diff(M.multi_dc_W)])<cfg.graphStableStep_W;
M.stable_charge=stable&M.multi_ac_W>=cfg.graphStableMinAC_W&M.multi_dc_W>0;
M.stable_discharge=stable&M.multi_ac_W<=-cfg.graphStableMinAC_W&M.multi_dc_W<0;
M.stable_ac_to_dc=M.stable_charge;
M.stable_dc_to_ac=M.stable_discharge;


M.vrm_grid_W=M.grid_W; % VRM grid channel, not external Grid15 meter
M.load_out_W=sum(M{:,cellstr("load_out"+string(1:3)+"_W")},2);
M.load_in_W=M.load_W-M.load_out_W;
M.mppt_vi_W=M.mppt_V.*M.mppt_A;
M.mppt_tracker_sum_W=sum(M{:,cellstr("mppt_tracker"+string(1:4)+"_W")},2);
M.mppt_tracker_residual_W=M.mppt_input_W-M.mppt_tracker_sum_W;
M.mppt_vi_residual_W=M.mppt_dc_W-M.mppt_vi_W;
M.mppt_system_residual_W=M.mppt_dc_W-M.mppt_system_reported_W;
M.bat_power_residual_W=M.bat_dc_W-M.bat_system_reported_W;
M.multi_reported_residual_W=M.multi_dc_W-M.multi_vebus_reported_W;
M.multi_reported_opposite_residual_W=M.multi_dc_W+M.multi_vebus_reported_W;
M.soc_difference_pct=M.bat_soc_pct-M.system_soc_pct;
M.MPPTStable=M.MPPTPairAvailable&M.ValidTimeStep&abs([NaN;diff(M.mppt_input_W)])<cfg.graphStableStep_W&abs([NaN;diff(M.mppt_dc_W)])<cfg.graphStableStep_W;
M.AllPhysicalPairs=M.MPPTPairAvailable&M.multi_pair_available&M.BatteryPairAvailable&isfinite(M.grid_W)&isfinite(M.load_W)&isfinite(M.pv_ac_W);
Summary=table(Time(1),Time(end),n,median(M.dt_s,'omitnan'),nnz(M.ValidTimeStep),nnz(M.MPPTPairAvailable),nnz(M.multi_pair_available),nnz(M.BatteryPairAvailable),nnz(M.AllPhysicalPairs),nnz(M.MPPTStable),nnz(M.stable_ac_to_dc),nnz(M.stable_dc_to_ac),'VariableNames',{'FirstUTC','LastUTC','Rows','MedianStep_s','ValidStepRows','MPPTPairRows','MultiPlusPairRows','BatteryPairRows','AllPhysicalPairRows','MPPTStableRows','StableACtoDCRows','StableDCtoACRows'});
Coverage=Map(:,{'Group','Code','Channel','Status','NativeFinite','MappedFinite','NativeOnlyFinite'});
Coverage.Mapped_pct=100*Coverage.MappedFinite/n;
% Diagnostic time-weighted residuals on contiguous valid pairs only. Trapezoidal
% integral is an estimate assuming point samples, not a full-period energy total.
names=["ac_residual_W","dc_balance_residual_W","system_residual_W","multi_loss_W","mppt_loss_W","mppt_tracker_residual_W","mppt_vi_residual_W","mppt_system_residual_W","bat_power_residual_W","multi_reported_residual_W","multi_reported_opposite_residual_W"]';
B=nan(numel(names),7);
for j=1:numel(names)
    r=M.(names(j)); prior=[NaN;r(1:end-1)];
    m=M.ValidTimeStep&isfinite(r)&isfinite(prior); B(j,1:2)=[nnz(m),sum(M.dt_s(m))/3600];
    if ~any(m), continue; end
    w=M.dt_s(m); a=prior(m); b=r(m); sw=sum(w);
    B(j,3:7)=[sum(w.*(a+b)/2)/sw,sum(w.*(abs(a)+abs(b))/2)/sw,sqrt(sum(w.*(a.^2+b.^2)/2)/sw),sum(w.*(a+b)/2)/3.6e6,nnz(b<0)];
end
Balance=[table(names,'VariableNames',{'Channel'}),array2table(B,'VariableNames',{'ValidSegments','Hours','Mean_W','MeanAbs_W','RMS_W','ApproxSignedIntegral_kWh','NegativeEndSamples'})];
end
