%% Neighbour demand and paired electrification scenarios
% Purpose      Draw the communities used for storage sizing and report the influence of
%              heat-pump and EV ownership on annual and monthly demand.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Run in Community_Load_Modelling after Community_calendar_validation.m. Set
%              the study design and optional exports in Section 1.
% Input        The mapped calendars, source profile libraries and producer ESS results used
%              by Community_load_design.m.
% Output       community_load_results/scenarios/Community_scenario_results.mat contains
%              Study and the demand summaries.
%              thesis_results/Community_scenario_analysis.csv supplies Chapter 5 values
%              (dataset CommunityScenarios).
% Conventions  Keep household identities fixed across electrification levels. The sizing stage reuses
%              the assignments from the demand report.
% Quality      Check paired assignments, annual energy balance, realised ownership counts
%              and the distribution of demand across the Monte Carlo realisations.
% Sources      Schlemminger et al., WPuQ v2.0, doi:10.5281/zenodo.5642902.
%              Surmann et al., CINES-REC-CITY, doi:10.24406/fordatis/408.
% AI support   AI tools assisted with restructuring, documentation and verification.
clearvars; clc; close all;

%% 1. Configuration
cfg.randomSeed = 42;
cfg.numberOfNeighbours = 6;            % community shown in the demand report
cfg.neighbourCounts = [4 6 8 12];      % nested sizes for the storage experiment
cfg.sourceYear = 2019;                 % Also supports 2020
cfg.numberOfRealizations = 100;
cfg.distributionMode = "Independent";  % "Independent" or "Joint"
cfg.ownershipMode = "FixedCount";      % "FixedCount" or "Bernoulli"
cfg.progressiveElectrification = true;
cfg.matchEVInhabitants = false;
cfg.localTimeZone = 'Europe/Vienna';
cfg.makePlots = true;
cfg.savePlots = true;
cfg.writeCSV = true;
cfg.writeThesisResults = true;

% [] uses None, Medium and Full (0%, 50%, 100%) in Community_load_design.
% A custom scenario table may use separate heat-pump and EV shares.
Scenarios = [];

%% 2. Prepare paired realizations
moduleFolder = fileparts(mfilename('fullpath'));
assert(~isempty(moduleFolder),'Save this script before running it.');
addpath(moduleFolder);
outputFolder = fullfile(moduleFolder,'community_load_results','scenarios');
if ~isfolder(outputFolder), mkdir(outputFolder); end
designCfg = cfg;
if cfg.distributionMode=="Independent" && cfg.ownershipMode=="FixedCount"
    assert(ismember(cfg.numberOfNeighbours,cfg.neighbourCounts), ...
        'The number of neighbours in the demand report must be one of the nested sizes.');
    designCfg.reportNeighbours = cfg.numberOfNeighbours;
    designCfg.numberOfNeighbours = max(cfg.neighbourCounts);
else
    % A single-size study also supports joint and Bernoulli ownership.
    designCfg = rmfield(designCfg,'neighbourCounts');
end
Study = Community_load_design(designCfg,Scenarios);
Scenarios = Study.Scenarios;
R = cfg.numberOfRealizations;
K = height(Scenarios);
rows = R*K;
runTables = cell(rows,1);
memberTables = cell(rows,1);
monthlyTables = cell(rows,1);
metadata = Study.metadata;

%% 3. Evaluate all scenarios and realizations
% Store summary tables, not repeated full time-series matrices.
for r = 1:R
    for s = 1:K
        k = (r-1)*K+s;
        [M,N,C,S,Q] = Community_load_model(Study,r,s);
        runTables{k} = S;
        memberTables{k} = addvars(M,repmat(r,height(M),1), ...
            repmat(Scenarios.Scenario(s),height(M),1),'Before',1, ...
            'NewVariableNames',{'Realization','Scenario'});
        monthlyTables{k} = addvars(Q,repmat(r,height(Q),1), ...
            repmat(Scenarios.Scenario(s),height(Q),1),'Before',1, ...
            'NewVariableNames',{'Realization','Scenario'});
        % All base loads and potential technology identities must be paired.
        if s==1
            base = N.household_kWh;
            ids = M(:,{'PhysicalHouseholdID','HouseholdProfileID', ...
                'PotentialHeatPumpProfileID','PotentialEVProfileID'});
        else
            assert(isequal(base,N.household_kWh),'Base load changed.');
            assert(isequal(ids,M(:,ids.Properties.VariableNames)), ...
                'Potential profile assignment changed across scenarios.');
        end
        assert(all(isfinite(C.community_load_kWh)), ...
            'Incomplete community demand.');
    end
    if mod(r,10)==0 || r==R
        fprintf('Evaluated %d / %d realizations.\n',r,R);
    end
end
RunSummary = vertcat(runTables{:});
MemberAudit = vertcat(memberTables{:});
MonthlyAudit = vertcat(monthlyTables{:});
assert(height(RunSummary)==R*K,'Incomplete run summary.');
assert(max(RunSummary.MaxBalanceError_kWh)<1e-9, ...
    'Energy balance failed.');
assert(all(RunSummary.BaseOnly+RunSummary.HeatPumpOnly+ ...
    RunSummary.EVOnly+RunSummary.Both==cfg.numberOfNeighbours), ...
    'Technology categories do not sum to neighbour count.');

%% 4. Scenario statistics
% Empirical quantiles, not confidence intervals or demographic forecasts.
ScenarioSummary = table;
for s = 1:K
    T = RunSummary(RunSummary.Scenario==Scenarios.Scenario(s),:);
    [~,order] = sort(T.Realization); T = T(order,:);
    q = empiricalQuantile(T.CommunityLoad_kWh,[0.05 0.5 0.95]);
    qp = empiricalQuantile(T.CommunityPeak_kW,[0.05 0.5 0.95]);
    row = table(Scenarios.Scenario(s),height(T), ...
        T.RequestedHeatPumpShare(1),T.RequestedEVShare(1), ...
        mean(T.RealizedHeatPumpShare),mean(T.RealizedEVShare), ...
        mean(T.BaseOnly),mean(T.HeatPumpOnly),mean(T.EVOnly), ...
        mean(T.Both),mean(T.ExistingHousehold_kWh), ...
        mean(T.NeighbourHousehold_kWh),mean(T.NeighbourHeatPump_kWh), ...
        mean(T.NeighbourEV_kWh),mean(T.CommunityLoad_kWh), ...
        q(1),q(2),q(3),mean(T.CommunityPeak_kW),qp(1),qp(2),qp(3), ...
        'VariableNames',{'Scenario','Realizations', ...
        'RequestedHeatPumpShare','RequestedEVShare', ...
        'MeanRealizedHeatPumpShare','MeanRealizedEVShare', ...
        'MeanBaseOnly','MeanHeatPumpOnly','MeanEVOnly','MeanBoth', ...
        'MeanExistingHousehold_kWh','MeanNeighbourHousehold_kWh', ...
        'MeanNeighbourHeatPump_kWh','MeanNeighbourEV_kWh', ...
        'MeanCommunityLoad_kWh','P05CommunityLoad_kWh', ...
        'P50CommunityLoad_kWh','P95CommunityLoad_kWh', ...
        'MeanCommunityPeak_kW','P05CommunityPeak_kW', ...
        'P50CommunityPeak_kW','P95CommunityPeak_kW'});
    ScenarioSummary = [ScenarioSummary;row]; %#ok<AGROW>
end

%% 4.1 Paired differences relative to first scenario
ref = RunSummary(RunSummary.Scenario==Scenarios.Scenario(1),:);
ref = sortrows(ref,'Realization');
PairedComparison = table;
for s = 1:K
    T = RunSummary(RunSummary.Scenario==Scenarios.Scenario(s),:);
    T = sortrows(T,'Realization');
    assert(isequal(T.Realization,ref.Realization),'Pairing mismatch.');
    assert(all(abs(T.NeighbourHousehold_kWh-ref.NeighbourHousehold_kWh) ...
        <1e-8),'Base energy differs between scenarios.');
    delta = T.CommunityLoad_kWh-ref.CommunityLoad_kWh;
    deltaPeak = T.CommunityPeak_kW-ref.CommunityPeak_kW;
    row = table(T.Realization,T.Scenario, ...
        repmat(Scenarios.Scenario(1),R,1),delta,deltaPeak, ...
        'VariableNames',{'Realization','Scenario','ReferenceScenario', ...
        'AdditionalLoad_kWh','PeakDifference_kW'});
    PairedComparison = [PairedComparison;row]; %#ok<AGROW>
end
if cfg.progressiveElectrification && cfg.distributionMode=="Independent"
    % Check all comparable pairs, including nonadjacent scenarios.
    for a = 1:K
        for b = 1:K
            if Scenarios.HeatPumpShare(a)<=Scenarios.HeatPumpShare(b) && ...
                    Scenarios.EVShare(a)<=Scenarios.EVShare(b)
                x = RunSummary.CommunityLoad_kWh(a:K:end);
                y = RunSummary.CommunityLoad_kWh(b:K:end);
                assert(all(y>=x-1e-8),'Nested load decreased.');
            end
        end
    end
elseif cfg.progressiveElectrification
    for s = 2:K
        x = RunSummary.CommunityLoad_kWh(s-1:K:end);
        y = RunSummary.CommunityLoad_kWh(s:K:end);
        assert(all(y>=x-1e-8),'Nested joint load decreased.');
    end
end
fprintf('\nScenario summary (%d paired realizations):\n',R);
disp(ScenarioSummary);

%% 5. Export compact study and audits
% Study contains mapped candidate arrays once and all assignment masks.
% Any individual scenario can be reconstructed without the raw inputs.
metadata.Quantiles = "Linear interpolation of ordered realization values";
metadata.ReferenceScenario = Scenarios.Scenario(1);
tmpMAT = [tempname(outputFolder) '.mat'];
try
    save(tmpMAT, ...
        'Study','Scenarios','RunSummary','ScenarioSummary','MemberAudit', ...
        'MonthlyAudit','PairedComparison','cfg','metadata','-v7');
    movefile(tmpMAT,fullfile(outputFolder,'Community_scenario_results.mat'),'f');
catch err
    if isfile(tmpMAT), delete(tmpMAT); end
    rethrow(err);
end
if cfg.writeCSV
    writetable(Scenarios,fullfile(outputFolder,'Community_Scenarios.csv'));
    writetable(RunSummary,fullfile(outputFolder,'Community_RunSummary.csv'));
    writetable(ScenarioSummary, ...
        fullfile(outputFolder,'Community_ScenarioSummary.csv'));
    writetable(MemberAudit,fullfile(outputFolder,'Community_MemberAudit.csv'));
    writetable(MonthlyAudit,fullfile(outputFolder,'Community_MonthlyAudit.csv'));
    writetable(PairedComparison, ...
        fullfile(outputFolder,'Community_PairedComparison.csv'));
end
if cfg.writeThesisResults
    keys = ["Realizations";"FirstSeed";"ReportNeighbours";"Scenarios";"SourceYear"];
    values = [R;cfg.randomSeed;cfg.numberOfNeighbours;K;cfg.sourceYear];
    units = ["runs";"seed";"households";"scenarios";"year"];
    contexts = ["Per scenario";"First realisation";"Demand summaries";"Electrification levels";"WPuQ homes"];
    for s = 1:K
        q = ScenarioSummary(s,:);
        prefix = "Scenario"+string(s);
        keys = [keys;prefix+"HPSharePct";prefix+"EVSharePct";prefix+"MeanNeighbourDemandMWh"]; %#ok<AGROW>
        values = [values;100*q.MeanRealizedHeatPumpShare;100*q.MeanRealizedEVShare; ...
            (q.MeanNeighbourHousehold_kWh+q.MeanNeighbourHeatPump_kWh+q.MeanNeighbourEV_kWh)/1000]; %#ok<AGROW>
        units = [units;"percent";"percent";"MWh"]; %#ok<AGROW>
        contexts = [contexts;repmat(q.Scenario,3,1)]; %#ok<AGROW>
    end
    writeThesisResults(fileparts(moduleFolder),'Community_scenario_analysis.csv', ...
        keys,values,units,contexts,metadata.AnnualStartUTC,metadata.AnnualEndUTCExclusive);
end
fprintf('Results saved in %s\n',outputFolder);

%% 6. Diagnostic plots
if cfg.makePlots
    x = 1:K;
    labels = cellstr(Scenarios.Scenario);
    f = figure('Name','Scenarios | Annual energy','Color','w');
    values = ScenarioSummary{:,{'MeanExistingHousehold_kWh', ...
        'MeanNeighbourHousehold_kWh','MeanNeighbourHeatPump_kWh', ...
        'MeanNeighbourEV_kWh'}}/1000;
    bar(x,values,'stacked'); grid on;
    xticks(x); xticklabels(labels); ylabel('Mean annual demand [MWh]');
    legend({'Existing household','Neighbour base','Heat pump','EV'}, ...
        'Location','best');
    title('Paired electrification scenarios');
    savePlot(f,outputFolder,'Scenarios_annual_energy',cfg.savePlots);

    f = figure('Name','Scenarios | Realized ownership','Color','w');
    values = ScenarioSummary{:,{'MeanBaseOnly','MeanHeatPumpOnly', ...
        'MeanEVOnly','MeanBoth'}}/cfg.numberOfNeighbours*100;
    bar(x,values,'stacked'); grid on; ylim([0 100]);
    xticks(x); xticklabels(labels); ylabel('Households [%]');
    legend({'Base only','HP only','EV only','HP + EV'},'Location','best');
    title('Mean realized technology distribution');
    savePlot(f,outputFolder,'Scenarios_ownership',cfg.savePlots);

    f = figure('Name','Scenarios | Demand variability','Color','w');
    tiledlayout(2,1);
    nexttile;
    plotRange(x,ScenarioSummary.P50CommunityLoad_kWh/1000, ...
        ScenarioSummary.P05CommunityLoad_kWh/1000, ...
        ScenarioSummary.P95CommunityLoad_kWh/1000);
    xticks(x); xticklabels(labels); ylabel('Annual demand [MWh]');
    title('Median and empirical 5th–95th percentiles');
    nexttile;
    plotRange(x,ScenarioSummary.P50CommunityPeak_kW, ...
        ScenarioSummary.P05CommunityPeak_kW, ...
        ScenarioSummary.P95CommunityPeak_kW);
    xticks(x); xticklabels(labels); ylabel('Annual peak demand [kW]');
    savePlot(f,outputFolder,'Scenarios_variability',cfg.savePlots);

    f = figure('Name','Scenarios | Monthly demand','Color','w');
    hold on;
    months = unique(MonthlyAudit.Month,'stable');
    for s = 1:K
        T = MonthlyAudit(MonthlyAudit.Scenario==Scenarios.Scenario(s),:);
        v = zeros(numel(months),1);
        for j = 1:numel(months)
            v(j) = mean(T.CommunityLoad_kWh(T.Month==months(j)));
        end
        plot(1:numel(months),v/1000,'o-','LineWidth',1.2);
    end
    grid on; xticks(1:numel(months));
    monthLabels = {'Jan','Feb','Mar','Apr','May','Jun', ...
        'Jul','Aug','Sep','Oct','Nov','Dec'};
    xticklabels(monthLabels(months)); ylabel('Mean monthly demand [MWh]');
    legend(labels,'Location','best'); title('Community seasonal demand');
    savePlot(f,outputFolder,'Scenarios_monthly',cfg.savePlots);
end

%% Local helper functions
function q = empiricalQuantile(x,p)
x = sort(x(:));
idx = 1+(numel(x)-1)*p;
a = floor(idx); b = ceil(idx);
q = reshape(x(a),size(p)).*(b-idx) + ...
    reshape(x(b),size(p)).*(idx-a);
same = a==b;
q(same) = x(a(same));
end

function plotRange(x,med,lo,hi)
errorbar(x,med,med-lo,hi-med,'o-','LineWidth',1.3);
grid on; xlim([0.5 numel(x)+0.5]);
end

function savePlot(f,folder,name,enabled)
if enabled
    savefig(f,fullfile(folder,[name '.fig']));
    exportgraphics(f,fullfile(folder,[name '.png']),'Resolution',150);
end
end

function writeThesisResults(project,filename,Key,Value,Unit,Context,first,last)
    folder = fullfile(project,'thesis_results');
    if ~isfolder(folder), mkdir(folder); end
    first.TimeZone = 'UTC'; last.TimeZone = 'UTC';
    first.Format = "yyyy-MM-dd'T'HH:mm:ss'Z'"; last.Format = first.Format;
    n = numel(Key);
    assert(numel(unique(Key))==n,'Duplicate thesis result key in %s.',filename);
    Display = compose('%.3f',Value);
    Display = string(regexprep(regexprep(Display,'0+$',''),'\.$',''));
    Display(~isfinite(Value)) = "NA";
    PeriodStartUTC = repmat(string(first),n,1);
    PeriodEndUTCExclusive = repmat(string(last),n,1);
    GeneratedUTC = repmat(string(datetime('now','TimeZone','UTC','Format',first.Format)),n,1);
    T = table(Key,Value,Unit,Display,Context,PeriodStartUTC,PeriodEndUTCExclusive,GeneratedUTC);
    tmp = [tempname(folder) '.csv'];
    try
        writetable(T,tmp,'Encoding','UTF-8');
        movefile(tmp,fullfile(folder,filename),'f');
    catch err
        if isfile(tmp), delete(tmp); end
        rethrow(err);
    end
end
