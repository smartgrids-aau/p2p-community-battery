%% Sizing of a separate community battery for peer-to-peer energy sharing
% Purpose      Compare annual direct sharing and additional sharing through community
%              storage for the same households at each tested capacity.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Place beside Community_storage_dispatch.m in Community_Storage. Run after
%              Community_scenario_analysis.m and the producer ESS replay. To export only
%              the direct-sharing figure, run Section 9 from Community_Storage. For the
%              capacity comparison at None electrification, run Section 10 on its own.
% Input        Community_scenario_results.mat contains the mapped profiles and random
%              assignments. ESS_simulation_results.mat contains the producer replay,
%              battery parameters and three-phase converter model.
% Output       results/Community_storage_results.mat and CSV tables of runs, summaries and
%              C50 to C95 thresholds. thesis_results/Community_storage_sizing.csv supplies
%              Chapter 5 and 6 values (dataset CommunityStorage). Sections 9 and 10 export
%              the Chapter 6 direct-sharing and battery comparison figures to results/.
% Conventions  The producer retains its private 24 kWh ESS. Only its remaining export is
%              available for sharing. Zero community capacity still allows direct sharing.
%              All capacities are nominal kWh.
% Quality      Compare community dispatch with ESS_model.m on a fixed sequence. Reproduce
%              the producer baseline, check the annual grid, paired ownership counts and
%              the increase over direct sharing.
% AI support   AI tools assisted with restructuring, documentation and verification.
clearvars; clc; close all;
%% 1. Set the community capacities, PV cases and outputs
capacities = 0:16:128;           % nominal community battery capacities [kWh]
heatmapCapacity = 32;            % additional sharing illustrated at this size
thresholdPct = 50:5:95;          % fractions of each draw's maximum additional sharing
pvFactors = [1 1 1];            % AC-IN, AC-OUT and available DC generation
makePlots = true;
savePlots = true;
writeCSV = true;
writeThesis = true;
assert(capacities(1)==0 && all(isfinite(capacities)) && all(diff(capacities)>0));
assert(~makePlots || ismember(heatmapCapacity,capacities),'Select a tested capacity for the heatmap.');
assert(size(pvFactors,2)==3 && all(isfinite(pvFactors) & pvFactors>=1,'all'));
assert(isequal(pvFactors(1,:),[1 1 1]) && size(unique(pvFactors,'rows'),1)==size(pvFactors,1));

%% 2. Load the producer baseline and the paired communities
stage = fileparts(mfilename('fullpath'));
project = fileparts(stage);
community = fullfile(project,'Community_Load_Modelling');
addpath(stage,community,fullfile(project,'ESS_Simulation'), ...
    fullfile(project,'Battery_Modelling'),fullfile(project,'MultiPlus_Modelling'));
essFile = fullfile(project,'ESS_Simulation','ess_results','ESS_simulation_results.mat');
studyFile = fullfile(community,'community_load_results','scenarios','Community_scenario_results.mat');
assert(isfile(essFile),'Run ESS_simulation first.');
assert(isfile(studyFile),'Run Community_scenario_analysis first.');
B = load(essFile,'ESS15','cfg','battery','multi');
S = load(studyFile,'Study');
study = S.Study;
clear S
E = B.ESS15;
cfg = study.cfg;
if isfield(cfg,'neighbourCounts') && ~isempty(cfg.neighbourCounts) && ...
        isfield(cfg,'reportNeighbours')
    neighbourCounts = cfg.neighbourCounts(:)';
    detailCount = cfg.reportNeighbours;
else
    % Earlier demand-only studies saved the mapped pool for a single size.
    % Rebuild the original nested sizing design once from that pool.
    neighbourCounts = [4 6 8 12];
    detailCount = 6;
    cfg.numberOfNeighbours = max(neighbourCounts);
    cfg.neighbourCounts = neighbourCounts;
    cfg.distributionMode = "Independent";
    cfg.ownershipMode = "FixedCount";
    cfg.progressiveElectrification = true;
    study = Community_load_design(cfg,[],study);
    fprintf('Using the mapped single-size study to build the nested sizing draws.\n');
end
assert(ismember(detailCount,neighbourCounts) && max(neighbourCounts)==cfg.numberOfNeighbours);
assert(B.battery.Capacity_kWh==24,'Private ESS must be the fixed 24 kWh baseline.');
assert(~isempty(E.Time.TimeZone) && ~isempty(study.Time.TimeZone));
assert(isequal(E.Time,study.Time(:)) && all(seconds(diff(E.Time))==900));
assert(max(abs(E.load_kWh-study.Existing_kWh(:)))<1e-9,'Household load mismatch.');
annual = study.Annual(:);
a = B.cfg.annualStartUTC;
b = B.cfg.annualEndUTCExclusive;
assert(islogical(annual) && isequal(annual,E.Time>=a & E.Time<b),'Annual reporting masks differ.');
assert(b==a+calyears(1) && nnz(annual)==seconds(b-a)/900,'Incomplete annual window.');

%% 3. Verify dispatch against the Chapter 4 component models
% Compare the virtual community AC connection with the single-capacity ESS
% at the same net AC surplus or deficit. Both start at the discharge reserve.
testExport = repmat([0;4;4;0;0;0.01;1;2],16,1);
testDemand = repmat([1;0;1;3;2;0;1;0],16,1);
testAnnual = true(size(testExport));
t = E.Time(1)+minutes(15*(0:numel(testExport)-1)');
direct = min(testExport,testDemand);
testInput = table(t,testExport-direct,zeros(size(t)),zeros(size(t)),testDemand-direct, ...
    'VariableNames',{'Time','pv_ac_in_kWh','pv_ac_out_kWh','pv_dc_corrected_kWh','load_kWh'});
testBattery = B.battery;
testBattery.Capacity_kWh = 16;
testCfg = B.cfg;
testCfg.initialSOC_pct = testBattery.SOCMin_pct;
ref = ESS_model(testInput,testBattery,B.multi,testCfg);
test = Community_storage_dispatch(testExport,testDemand,[0 16],testBattery,B.multi,testCfg,testAnnual);
assert(test.StorageShared_kWh(1)==0 && test.StorageGridImport_kWh(1)==0);
assert(max(abs(test.DirectShared_kWh-sum(direct)))<1e-8,'Direct sharing mismatch.');
assert(abs(test.ClosingEnergy_kWh(2)-ref.battery_end_kWh(end))<1e-7);
assert(abs(test.UnsharedExport_kWh(2)-sum(ref.grid_export_kWh))<1e-7);
assert(abs(test.NeighbourGridPurchase_kWh(2)+test.StorageGridImport_kWh(2) ...
    -sum(ref.grid_import_kWh))<1e-7,'Community ESS regression failed.');

%% 4. Reproduce producer dispatch for each PV configuration
base = E(:,{'Time','load_kWh','pv_ac_in_kWh','pv_ac_out_kWh'});
exports = zeros(height(E),size(pvFactors,1));
imports = zeros(size(pvFactors,1),1);
for v = 1:size(pvFactors,1)
    producerInput = base;
    producerInput.pv_ac_in_kWh = base.pv_ac_in_kWh*pvFactors(v,1);
    producerInput.pv_ac_out_kWh = base.pv_ac_out_kWh*pvFactors(v,2);
    producerInput.pv_dc_corrected_kWh = E.pv_dc_available_kWh*pvFactors(v,3);
    replay = ESS_model(producerInput,B.battery,B.multi,B.cfg);
    if v==1
        assert(max(abs(replay.grid_net_kWh-E.grid_net_kWh))<1e-7,'Private replay mismatch.');
    end
    exports(:,v) = replay.grid_export_kWh;
    imports(v) = sum(replay.grid_import_kWh(annual));
end

%% 5. Evaluate the same community across all battery capacities
R = numel(study.Design);
K = height(study.Scenarios);
V = size(pvFactors,1);
rows = cell(R,K,V,numel(neighbourCounts));
for r = 1:R
    for s = 1:K
        [members,loads] = Community_load_model(study,r,s,max(neighbourCounts));
        for j = 1:numel(neighbourCounts)
            n = neighbourCounts(j);
            idx = 1:n;
            assert(sum(members.HasHeatPump(idx))==round(n*study.Scenarios.HeatPumpShare(s)));
            assert(sum(members.HasEV(idx))==round(n*study.Scenarios.EVShare(s)));
            demand = sum(loads.load_kWh(:,idx),2);
            for v = 1:V
                T = Community_storage_dispatch(exports(:,v),demand,capacities, ...
                    B.battery,B.multi,B.cfg,annual);
                T.Realization = repmat(r,height(T),1);
                T.Scenario = repmat(study.Scenarios.Scenario(s),height(T),1);
                T.NumberOfNeighbours = repmat(n,height(T),1);
                T.PVCase = repmat(v,height(T),1);
                T.PrivateImport_kWh = repmat(imports(v),height(T),1);
                T.PrivateExport_kWh = repmat(sum(exports(annual,v)),height(T),1);
                T.CommunityShared_kWh = T.DirectShared_kWh + T.StorageShared_kWh;
                T.AdditionalShared_kWh = T.CommunityShared_kWh - T.CommunityShared_kWh(1);
                assert(max(abs(T.AdditionalShared_kWh-T.StorageShared_kWh))<1e-7);
                rows{r,s,v,j} = T;
            end
        end
    end
    fprintf('Completed community %d of %d\n',r,R);
end
%% 6. Summarise Monte Carlo outcomes and size each realisation
Runs = vertcat(rows{:});
assert(height(Runs)==R*K*V*numel(neighbourCounts)*numel(capacities),'Incomplete sweep.');
keys = {'PVCase','Scenario','NumberOfNeighbours','Capacity_kWh'};
Summary = groupsummary(Runs,keys,'mean', ...
    {'DirectShared_kWh','StorageShared_kWh','CommunityShared_kWh', ...
     'AdditionalShared_kWh','NetGridPurchaseSaving_kWh','SavingPerAddedBlock_kWh'});
[group, spread] = findgroups(Runs(:,keys));
bounds = splitapply(@(x) reshape(quantile(x,[0.05 0.50 0.95]),1,3), ...
    Runs.CommunityShared_kWh,group);
spread.P05CommunityShared_kWh = bounds(:,1);
spread.P50CommunityShared_kWh = bounds(:,2);
spread.P95CommunityShared_kWh = bounds(:,3);
Summary = join(Summary,spread,'Keys',keys);
% Size each realization against its own maximum gain above direct sharing.
runKeys = {'PVCase','Scenario','NumberOfNeighbours','Realization'};
[runGroup, Thresholds] = findgroups(Runs(:,runKeys));
Thresholds.MaxAdditionalShared_kWh = splitapply(@max,Runs.AdditionalShared_kWh,runGroup);
selected = splitapply(@(c,e) firstCapacities(c,e,thresholdPct), ...
    Runs.Capacity_kWh,Runs.AdditionalShared_kWh,runGroup);
Thresholds = [Thresholds array2table(selected, ...
    'VariableNames',cellstr(compose("C%d_kWh",thresholdPct)))];
%% 7. Save the simulation results and the values for LaTeX
out = fullfile(stage,'results');
if ~isfolder(out), mkdir(out); end
Design = study.Design;
Scenarios = study.Scenarios;
tmpMAT = [tempname(out) '.mat'];
try
    save(tmpMAT,'Runs','Summary','Thresholds','thresholdPct', ...
        'pvFactors','capacities','a','b','cfg','Design','Scenarios','neighbourCounts','heatmapCapacity','detailCount');
    movefile(tmpMAT,fullfile(out,'Community_storage_results.mat'),'f');
catch err
    if isfile(tmpMAT), delete(tmpMAT); end
    rethrow(err);
end
if writeCSV
    writetable(Runs,fullfile(out,'Community_storage_runs.csv'));
    writetable(Summary,fullfile(out,'Community_storage_summary.csv'));
    writetable(Thresholds,fullfile(out,'Community_storage_thresholds.csv'));
end
if writeThesis
    keys = ["Realizations";"Scenarios";"StudyQuarters";"PrivateCapacityKWh"; ...
        "CapacityCount";"MaxCapacityKWh";"DetailNeighbours";"NeighbourSizes";"PVConfigurations"];
    values = [R;K;nnz(annual);B.battery.Capacity_kWh;numel(capacities); ...
        max(capacities);detailCount;numel(neighbourCounts);V];
    units = ["runs";"scenarios";"intervals";"kWh";"capacities";"kWh";"households";"sizes";"cases"];
    contexts = ["Per scenario";"Electrification levels";"Study year";"Producer ESS"; ...
        "Includes zero";"Largest capacity tested";"Detail plots";"Nested community sizes";"Producer PV cases"];
    for j = 1:numel(neighbourCounts)
        keys(end+1,1) = "Size"+string(j)+"Neighbours";
        values(end+1,1) = neighbourCounts(j); units(end+1,1) = "households";
        contexts(end+1,1) = "Neighbour count";
    end
    for v = 1:V
        for s = 1:K
            for j = 1:numel(neighbourCounts)
                n = neighbourCounts(j);
                name = Scenarios.Scenario(s);
                prefix = "PV"+string(v)+"Scenario"+string(s)+"Size"+string(j);
                ctx = name+" / "+string(n)+" neighbours";
                mask = Thresholds.PVCase==v & Thresholds.Scenario==name & Thresholds.NumberOfNeighbours==n;
                ordered = sort(Thresholds{mask,cellstr(compose("C%d_kWh",thresholdPct))},1);
                assert(size(ordered,1)==R);
                % Smallest tested size reaching the target in at least half the draws.
                keys = [keys;prefix+"C"+string(thresholdPct(:))+"KWh"]; %#ok<AGROW>
                values = [values;ordered(ceil(R/2),:)']; %#ok<AGROW>
                units = [units;repmat("kWh",numel(thresholdPct),1)]; %#ok<AGROW>
                contexts = [contexts;repmat(ctx,numel(thresholdPct),1)]; %#ok<AGROW>
                mask = Summary.PVCase==v & Summary.Scenario==name & Summary.NumberOfNeighbours==n;
                q = sortrows(Summary(mask,:),'Capacity_kWh');
                for c = 1:height(q)
                    label = prefix+"Capacity"+string(c);
                    keys = [keys;label+"KWh";label+"DirectMWh";label+"StoredMWh";label+"SharedMWh"; ...
                        label+"P05MWh";label+"P50MWh";label+"P95MWh"]; %#ok<AGROW>
                    values = [values;q.Capacity_kWh(c);[q.mean_DirectShared_kWh(c);q.mean_StorageShared_kWh(c); ...
                        q.mean_CommunityShared_kWh(c);q.P05CommunityShared_kWh(c); ...
                        q.P50CommunityShared_kWh(c);q.P95CommunityShared_kWh(c)]/1000]; %#ok<AGROW>
                    units = [units;"kWh";repmat("MWh",6,1)]; %#ok<AGROW>
                    contexts = [contexts;repmat(ctx,7,1)]; %#ok<AGROW>
                end
            end
        end
    end
    writeThesisResults(project,'Community_storage_sizing.csv',keys,values,units,contexts,a,b);
end
fprintf('Community storage results saved in %s\n',out);

%% 8. Plot energy shared across capacities and community sizes
if ~makePlots, return; end
colors = lines(K);
for v = 1:V
    comparison = studyFigure(sprintf('Community sharing | PV case %d',v));
    overview = axes('Parent',comparison);
    hold(overview,'on');
    for s = 1:K
        name = string(study.Scenarios.Scenario(s));
        Q = sortrows(Summary(Summary.PVCase==v & Summary.Scenario==name & Summary.NumberOfNeighbours==detailCount,:),'Capacity_kWh');
        x = Q.Capacity_kWh;
        y = Q.mean_CommunityShared_kWh;
        color = colors(s,:);
        plot(overview,x,y,'-o','Color',color,'LineWidth',1.8,'DisplayName',name);

        detail = studyFigure(char(name));
        ax = axes('Parent',detail);
        hold(ax,'on');
        fill(ax,[x; flipud(x)], ...
            [Q.P05CommunityShared_kWh; flipud(Q.P95CommunityShared_kWh)], ...
            color,'EdgeColor','none','FaceAlpha',0.20,'DisplayName','P05–P95');
        plot(ax,x,y,'-o','Color',color,'LineWidth',2,'DisplayName','Mean');
        title(ax,sprintf('%s | %d neighbours | %d realizations',name,detailCount,R),'Interpreter','none');
        formatSharingAxes(ax,capacities);
        stem = sprintf('Community_sharing_PV%d_%02d_%s',v,s,matlab.lang.makeValidName(char(name)));
        savePlot(detail,out,stem,savePlots);
    end
    title(overview,sprintf('Mean community sharing | %d neighbours',detailCount));
    formatSharingAxes(overview,capacities);
    stem = sprintf('Community_sharing_PV%d_means',v);
    savePlot(comparison,out,stem,savePlots);
    panels = studyFigure('Effect of community size');
    layout = tiledlayout(panels,1,K,'TileSpacing','compact');
    axesList = gobjects(K,1);
    sizeColors = lines(numel(neighbourCounts));
    gain = zeros(K,numel(neighbourCounts));
    for s = 1:K
        name = Scenarios.Scenario(s);
        ax = nexttile(layout);
        axesList(s) = ax;
        hold(ax,'on');
        for j = 1:numel(neighbourCounts)
            n = neighbourCounts(j);
            Q = sortrows(Summary(Summary.PVCase==v & Summary.Scenario==name & ...
                Summary.NumberOfNeighbours==n,:),'Capacity_kWh');
            plot(ax,Q.Capacity_kWh,Q.mean_CommunityShared_kWh,'-o','Color',sizeColors(j,:), ...
                'LineWidth',1.6,'DisplayName',sprintf('%d neighbours',n));
            gain(s,j) = Q.mean_AdditionalShared_kWh(Q.Capacity_kWh==heatmapCapacity);
        end
        title(ax,name);
        grid(ax,'on');
        xticks(ax,capacities);
    end
    linkaxes(axesList,'xy');
    xlabel(layout,'Community battery capacity [kWh]');
    ylabel(layout,'Mean energy shared within the community [kWh/year]');
    lg = legend(axesList(end),'Orientation','horizontal');
    lg.Layout.Tile = 'south';
    stem = sprintf('Community_sharing_PV%d_by_size',v);
    savePlot(panels,out,stem,savePlots);

    thresholdFigure = studyFigure('Community battery sizing targets');
    tiles = tiledlayout(thresholdFigure,1,K,'TileSpacing','compact');
    for s = 1:K
        ax = nexttile(tiles);
        hold(ax,'on');
        name = Scenarios.Scenario(s);
        for j = 1:numel(neighbourCounts)
            n = neighbourCounts(j);
            mask = Thresholds.PVCase==v & Thresholds.Scenario==name & ...
                Thresholds.NumberOfNeighbours==n;
            ordered = sort(Thresholds{mask,cellstr(compose("C%d_kWh",thresholdPct))},1);
            assert(size(ordered,1)==R,'Incomplete threshold group.');
            % Empirical inverse CDF: first tested size covering at least half the runs.
            typical = ordered(ceil(R/2),:);
            stairs(ax,thresholdPct,typical,'-o','Color',sizeColors(j,:), ...
                'LineWidth',1.6,'DisplayName',sprintf('%d neighbours',n));
        end
        title(ax,name);
        grid(ax,'on');
        set(ax,'XLim',thresholdPct([1 end]),'XTick',thresholdPct, ...
            'YLim',capacities([1 end]),'YTick',capacities,'Layer','top');
    end
    xlabel(tiles,'Target share of maximum additional annual energy shared [%]');
    ylabel(tiles,'Community battery capacity [kWh]');
    title(tiles,'Minimum tested capacity sufficient for at least 50% of realizations');
    lg = legend(ax,'Orientation','horizontal');
    lg.Layout.Tile = 'south';
    stem = sprintf('Community_sizing_PV%d_C50_C95',v);
    savePlot(thresholdFigure,out,stem,savePlots);

    f = studyFigure('Additional sharing from storage');
    h = heatmap(f,string(neighbourCounts),Scenarios.Scenario,gain);
    h.XLabel = 'Number of neighbouring households';
    h.YLabel = 'Electrification level';
    h.Title = sprintf('Additional energy shared at %d kWh versus 0 kWh [kWh/year]',heatmapCapacity);
    h.CellLabelFormat = '%.0f';
    stem = sprintf('Community_sharing_PV%d_gain_%dkWh',v,heatmapCapacity);
    savePlot(f,out,stem,savePlots);
end

%% 9. Plot direct sharing by neighbour count from the saved simulation
% This section can also run on its own after a completed sizing run.
directPlotFolder = fullfile(fileparts(mfilename('fullpath')),'results');
directData = load(fullfile(directPlotFolder,'Community_storage_results.mat'), ...
    'Summary','Scenarios','detailCount');
if ~exist('savePlots','var'), savePlots = true; end
baselineRows = directData.Summary(directData.Summary.Capacity_kWh==0,:);
scenarioNames = directData.Scenarios.Scenario;
scenarioColors = lines(numel(scenarioNames));
scenarioMarkers = {'o','s','^','d','v','>'};

for pvCase = unique(baselineRows.PVCase)'
    baseCase = baselineRows(baselineRows.PVCase==pvCase,:);
    directFigure = studyFigure(sprintf('Direct sharing by neighbour count | PV case %d',pvCase));
    ax = axes('Parent',directFigure);
    hold(ax,'on');
    for s = 1:numel(scenarioNames)
        points = sortrows(baseCase(baseCase.Scenario==scenarioNames(s),:),'NumberOfNeighbours');
        marker = scenarioMarkers{1+mod(s-1,numel(scenarioMarkers))};
        plot(ax,points.NumberOfNeighbours,points.mean_DirectShared_kWh/1000, ...
            'LineStyle','-','Marker',marker,'LineWidth',1.8,'MarkerSize',7, ...
            'Color',scenarioColors(s,:),'DisplayName',char(scenarioNames(s)));
    end
    xline(ax,directData.detailCount,':','Color',[0.4 0.4 0.4],'HandleVisibility','off');
    xticks(ax,unique(baseCase.NumberOfNeighbours));
    ylim(ax,[0 Inf]);
    xlabel(ax,'Number of neighbouring households');
    ylabel(ax,'Mean annual direct sharing [MWh]');
    grid(ax,'on');
    legend(ax,'Location','northwest','Interpreter','none');
    stem = sprintf('Community_direct_sharing_PV%d_by_size',pvCase);
    savePlot(directFigure,directPlotFolder,stem,savePlots);
end

%% 10. Plot the battery contribution at None electrification from saved results
% The reference installation has six potential neighbours and a 32 kWh community battery.
storagePlotFolder = fullfile(fileparts(mfilename('fullpath')),'results');
storagePlotData = load(fullfile(storagePlotFolder,'Community_storage_results.mat'), ...
    'Summary','detailCount');
if ~exist('savePlots','var'), savePlots = true; end
referenceCapacity_kWh = 32;
noneRows = storagePlotData.Summary(storagePlotData.Summary.Scenario=="None",:);
sizeMarkers = {'o','s','^','v','>','<'};

for pvCase = unique(noneRows.PVCase)'
    caseRows = noneRows(noneRows.PVCase==pvCase,:);
    sizes = unique(caseRows.NumberOfNeighbours);
    sizeColors = lines(numel(sizes));
    gainFigure = studyFigure(sprintf('Additional sharing | None electrification | PV case %d',pvCase));
    ax = axes('Parent',gainFigure);
    hold(ax,'on');
    for j = 1:numel(sizes)
        points = sortrows(caseRows(caseRows.NumberOfNeighbours==sizes(j),:),'Capacity_kWh');
        plot(ax,points.Capacity_kWh,points.mean_AdditionalShared_kWh/1000, ...
            'LineStyle','-','Marker',sizeMarkers{1+mod(j-1,numel(sizeMarkers))}, ...
            'LineWidth',1.8,'MarkerSize',6,'Color',sizeColors(j,:), ...
            'DisplayName',sprintf('%d neighbours',sizes(j)));
    end
    ref = caseRows(caseRows.NumberOfNeighbours==storagePlotData.detailCount & ...
        caseRows.Capacity_kWh==referenceCapacity_kWh,:);
    if ~isempty(ref)
        plot(ax,ref.Capacity_kWh,ref.mean_AdditionalShared_kWh/1000,'kd', ...
            'MarkerSize',10,'MarkerFaceColor','w','LineWidth',1.7,'HandleVisibility','off');
    end
    xticks(ax,unique(caseRows.Capacity_kWh));
    ylim(ax,[0 Inf]);
    xlabel(ax,'Community battery capacity [kWh]');
    ylabel(ax,'Mean additional annual sharing [MWh]');
    grid(ax,'on');
    legend(ax,'Location','southoutside','Orientation','horizontal','Interpreter','none');
    stem = sprintf('Community_additional_sharing_PV%d_None_by_size',pvCase);
    savePlot(gainFigure,storagePlotFolder,stem,savePlots);
end

%% Local functions
function formatSharingAxes(ax,capacities)
    grid(ax,'on');
    xticks(ax,capacities);
    xlabel(ax,'Community battery capacity [kWh]');
    ylabel(ax,'Energy shared within the community [kWh/year]');
    legend(ax,'Location','best','Interpreter','none');
end

function sizes = firstCapacities(capacity,gain,percent)
    assert(all(isfinite(gain)) && any(capacity==0 & gain==0), ...
        'Expected finite gains and a zero-capacity baseline.');
    peak = max(gain);
    sizes = zeros(1,numel(percent));
    for k = 1:numel(percent)
        target = peak*(percent(k)/100);
        sizes(k) = min(capacity(gain>=target));
    end
end

function fig = studyFigure(name)
    fig = figure('Name',name,'Color','w','Units','centimeters','Position',[2 2 24 13.5]);
end

function savePlot(fig,folder,stem,enabled)
    if enabled
        savefig(fig,fullfile(folder,[stem '.fig']));
        exportgraphics(fig,fullfile(folder,[stem '.png']),'Resolution',300);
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
