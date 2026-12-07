function Study = Community_load_design(cfg,Scenarios,mappedStudy)
% Monte Carlo design for neighbouring households
% Purpose      Draw reproducible household and technology assignments for comparing
%              electrification scenarios and community sizes.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Called by Community_scenario_analysis.m. An optional third argument reuses
%              the candidate pool of a previously mapped Study.
% Input        Configuration, optional scenario table (pass [] for the thesis levels), the
%              Chapter 3 profile libraries, calendar maps and producer ESS output.
% Output       Study contains the mapped candidate pool, random seeds, member indices,
%              technology ownership and the annual reporting mask.
% Conventions  Sample distinct WPuQ homes and potential CINES home chargers per
%              realisation. Reuse each home and its matched heat pump across scenarios.
% Quality      Validate catalogue links, study-year energy totals, integer ownership counts
%              and nested membership for paired comparisons.
% Sources      Schlemminger et al., WPuQ v2.0, doi:10.5281/zenodo.5642902.
%              Surmann et al., CINES-REC-CITY, doi:10.24406/fordatis/408.
% AI support   AI tools assisted with restructuring, documentation and verification.

%% 1. Configuration validation
required = {'randomSeed','numberOfNeighbours','sourceYear', ...
    'numberOfRealizations','distributionMode','ownershipMode', ...
    'progressiveElectrification','matchEVInhabitants','localTimeZone'};
assert(all(isfield(cfg,required)),'Incomplete community configuration.');
validateattributes(cfg.numberOfNeighbours,{'numeric'}, ...
    {'scalar','integer','positive','finite'});
validateattributes(cfg.numberOfRealizations,{'numeric'}, ...
    {'scalar','integer','positive','finite'});
validateattributes(cfg.randomSeed,{'numeric'}, ...
    {'scalar','integer','nonnegative','finite'});
assert(cfg.randomSeed+cfg.numberOfRealizations-1<=2^32-1, ...
    'Realization seeds exceed the RandStream seed range.');
validateattributes(cfg.sourceYear,{'numeric'},{'scalar','integer','finite'});
assert(islogical(cfg.progressiveElectrification) && ...
    isscalar(cfg.progressiveElectrification),'Invalid progressive flag.');
assert(islogical(cfg.matchEVInhabitants) && ...
    isscalar(cfg.matchEVInhabitants),'Invalid EV matching flag.');
if isempty(Scenarios)
    names = ["None";"Medium";"Full"];
    shares = [0;0.5;1];
    if cfg.distributionMode=="Independent"
        Scenarios = table(names,shares,shares,'VariableNames', ...
            {'Scenario','HeatPumpShare','EVShare'});
    else
        Scenarios = table(names,[1;0.25;0],[0;0.25;0],[0;0.25;0],[0;0.25;1], ...
            'VariableNames',{'Scenario','BaseOnlyShare','HeatPumpOnlyShare','EVOnlyShare','BothShare'});
    end
end
assert(istable(Scenarios) && height(Scenarios)>0 && ...
    ismember('Scenario',Scenarios.Properties.VariableNames), ...
    'Provide a nonempty scenario table with Scenario names.');
Scenarios.Scenario = string(Scenarios.Scenario);
assert(all(~ismissing(Scenarios.Scenario) & ...
    strlength(Scenarios.Scenario)>0) && ...
    numel(unique(Scenarios.Scenario))==height(Scenarios), ...
    'Scenario names must be nonempty and unique.');
assert(ismember(cfg.distributionMode,["Independent","Joint"]), ...
    'Unknown distribution mode.');
assert(ismember(cfg.ownershipMode,["FixedCount","Bernoulli"]), ...
    'Unknown ownership mode.');
if cfg.distributionMode=="Independent"
    cols = {'HeatPumpShare','EVShare'};
else
    cols = {'BaseOnlyShare','HeatPumpOnlyShare','EVOnlyShare','BothShare'};
    assert(cfg.ownershipMode=="FixedCount", ...
        'Joint distributions currently require FixedCount.');
end
assert(all(ismember(cols,Scenarios.Properties.VariableNames)), ...
    'Scenario table does not match the distribution mode.');
shares = Scenarios{:,cols};
assert(isnumeric(shares) && all(isfinite(shares(:))) && ...
    all(shares(:)>=0 & shares(:)<=1),'Shares must be in [0,1].');
if cfg.distributionMode=="Joint"
    assert(all(abs(sum(shares,2)-1)<1e-10), ...
        'Joint shares must sum to one in each scenario.');
end

% An existing scenario MAT contains the full mapped candidate pool.
if nargin>=3
    assert(cfg.sourceYear==mappedStudy.cfg.sourceYear && ...
        strcmp(cfg.localTimeZone,mappedStudy.cfg.localTimeZone),'Mapped study settings differ.');
    Pool = mappedStudy.Pool;
    Time = mappedStudy.Time;
    annual = mappedStudy.Annual;
    existing = mappedStudy.Existing_kWh;
    metadata = mappedStudy.metadata;
else
    %% 2. Load validated upstream stages
    moduleFolder = fileparts(mfilename('fullpath'));
    assert(~isempty(moduleFolder),'Save this script before running it.');
    project = fileparts(moduleFolder);
    results = fullfile(moduleFolder,'community_load_results');
    lib = fullfile(results,'libraries');
    H = readStage(fullfile(lib,'Household_profiles.mat'), ...
        {'Profiles','Catalog'});
    HP = readStage(fullfile(lib,'HeatPump_profiles.mat'), ...
        {'Profiles','Catalog'});
    EV = readStage(fullfile(lib,'ElectricVehicle_profiles.mat'), ...
        {'Profiles','Catalog'});
    C = readStage(fullfile(results,'calendar','Community_calendar_maps.mat'), ...
        {'Maps','Time','ProfileAudit','metadata','cfg'});
    S = readStage(fullfile(project,'ESS_Simulation','ess_results', ...
        'ESS_simulation_results.mat'),{'ESS15','cfg'});
    Time = C.Time(:);
    assert(isequal(Time,S.ESS15.Time(:)), ...
        'ESS timeline changed. Rerun Community_calendar_validation.');
    assert(strcmp(cfg.localTimeZone,C.cfg.localTimeZone), ...
        'Calendar timezone differs. Rerun calendar validation.');
    annualStart = S.cfg.annualStartUTC;
    annualEnd = S.cfg.annualEndUTCExclusive;
    assert(annualStart==C.metadata.AnnualStartUTC && ...
        annualEnd==C.metadata.AnnualEndUTCExclusive, ...
        'Annual period changed. Rerun calendar validation.');
    annual = Time>=annualStart & Time<annualEnd;
    assert(nnz(annual)==seconds(annualEnd-annualStart)/900, ...
        'Annual evaluation interval is incomplete.');
    assert(all(seconds(diff(Time))==900),'Target grid is not contiguous.');
    existing = S.ESS15.load_kWh(:);
    assert(all(isfinite(existing) & existing>=0), ...
        'Existing household load is incomplete or negative.');
    clear S
    checkCatalog(H); checkCatalog(HP); checkCatalog(EV);

    %% 3. Select common matched single-family candidate pool
    HC = H.Catalog; PC = HP.Catalog; EC = EV.Catalog;
    [hpFound,hpLocation] = ismember(HC.MatchedHeatPumpProfileID,PC.ProfileID);
    pairOK = false(height(HC),1);
    z = find(hpFound);
    pairOK(z) = PC.DefaultSingleFamilyEligible(hpLocation(z)) & ...
        PC.MatchedHouseholdProfileID(hpLocation(z))==HC.ProfileID(z) & ...
        PC.SourceYear(hpLocation(z))==HC.SourceYear(z);
    basePool = find(HC.Dataset=="WPuQ" & HC.BuildingType=="SingleFamily" & ...
        HC.SourceYear==cfg.sourceYear & HC.HasMatchedHeatPump & pairOK);
    [~,order] = sort(HC.ProfileID(basePool));
    basePool = basePool(order);
    assert(numel(unique(HC.PhysicalHouseholdID(basePool)))==numel(basePool), ...
        'Duplicate physical households in selected source year.');
    n = cfg.numberOfNeighbours;
    assert(n<=numel(basePool), ...
        'Requested %d neighbours, but only %d matched houses in source year.', ...
        n,numel(basePool));
    %% 4. Map all eligible candidates once
    % Potential EVs are assigned even when inactive, to make paired comparisons.
    evPool = find(EC.Dataset=="CINES-REC-CITY" & ...
        EC.LibraryCategory=="HomeCharging");
    [~,order] = sort(EC.ProfileID(evPool));
    evPool = evPool(order);
    assert(n<=numel(evPool), ...
        ['Paired design requires one distinct potential EV per neighbour. ' ...
         'Requested %d; only %d EVs available.'],n,numel(evPool));
    Pool.Households = HC(basePool,:);
    Pool.HeatPumps = PC(hpLocation(basePool),:);
    Pool.EVs = EC(evPool,:);
    N = numel(Time);
    Pool.Household_kWh = zeros(N,numel(basePool));
    Pool.HeatPump_kWh = zeros(N,numel(basePool));
    Pool.EV_kWh = zeros(N,numel(evPool));
    Pool.SourceHousehold_kWh = zeros(numel(basePool),1);
    Pool.SourceHeatPump_kWh = zeros(numel(basePool),1);
    Pool.SourceEV_kWh = zeros(numel(evPool),1);
    for j = 1:numel(basePool)
        h = H.Profiles(basePool(j));
        p = HP.Profiles(hpLocation(basePool(j)));
        assert(isequal(h.Time(:),p.Time(:)), ...
            'Matched heat pump has a different source timeline.');
        [Pool.Household_kWh(:,j),Pool.SourceHousehold_kWh(j)] = ...
            mapProfile(h,C,annual);
        [Pool.HeatPump_kWh(:,j),Pool.SourceHeatPump_kWh(j)] = ...
            mapProfile(p,C,annual);
    end
    for j = 1:numel(evPool)
        [Pool.EV_kWh(:,j),Pool.SourceEV_kWh(j)] = ...
            mapProfile(EV.Profiles(evPool(j)),C,annual);
    end
    fprintf('Mapped %d matched houses and %d potential EV profiles.\n', ...
        numel(basePool),numel(evPool));

    metadata.CalendarMapping = C.metadata.Method;
    metadata.AnnualStartUTC = annualStart;
    metadata.AnnualEndUTCExclusive = annualEnd;
end
n = cfg.numberOfNeighbours;
houseCount = height(Pool.Households);
evCount = height(Pool.EVs);
assert(n<=min(houseCount,evCount),'Insufficient distinct house or EV profiles.');
blockEnds = n;
if isfield(cfg,'neighbourCounts') && ~isempty(cfg.neighbourCounts)
    blockEnds = cfg.neighbourCounts(:)';
    validateattributes(blockEnds,{'numeric'},{'nonempty','integer','increasing','positive','finite'});
    assert(blockEnds(end)==n && cfg.distributionMode=="Independent" && ...
        cfg.ownershipMode=="FixedCount",'Nested sizes require independent fixed counts.');
    quotas = diff([0 blockEnds])' * shares(:)'; % Rows are added blocks; columns are technology shares.
    assert(all(abs(quotas-round(quotas))<1e-10,'all'), ...
        'Choose neighbour counts compatible with the electrification shares.');
end

%% 5. Draw paired communities using one reproducible stream per realisation
R = cfg.numberOfRealizations;
K = height(Scenarios);
Design = repmat(struct('Seed',0,'HouseIndex',[],'EVIndex',[], ...
    'HasHeatPump',[],'HasEV',[]),R,1);
for r = 1:R
    seed = cfg.randomSeed+r-1;
    stream = RandStream('mt19937ar','Seed',seed);
    h = randperm(stream,houseCount,n)';
    uHP = rand(stream,n,1);
    uEV = rand(stream,n,1);
    % Assign each potential EV once, regardless of scenario ownership.
    e = zeros(n,1);
    available = (1:evCount)';
    for j = 1:n
        candidates = available;
        if cfg.matchEVInhabitants
            occupants = Pool.Households.NumberOfInhabitants(h(j));
            delta = abs(Pool.EVs.NumberOfInhabitants(candidates)-occupants);
            valid = isfinite(delta);
            if any(valid)
                candidates = candidates(valid & delta==min(delta(valid)));
            end
        end
        e(j) = candidates(randi(stream,numel(candidates)));
        available(available==e(j)) = [];
    end
    hp = false(n,K); ev = false(n,K);
    if cfg.distributionMode=="Independent"
        for s = 1:K
            if ~cfg.progressiveElectrification && s>1
                uHP = rand(stream,n,1); uEV = rand(stream,n,1);
            end
            first = 1;
            for last = blockEnds
                idx = first:last;
                hp(idx,s) = ownership(uHP(idx),shares(s,1),cfg.ownershipMode);
                ev(idx,s) = ownership(uEV(idx),shares(s,2),cfg.ownershipMode);
                first = last+1;
            end
        end
    else
        previous = ones(n,1); % 1=base, 2=HP, 3=EV, 4=both
        for s = 1:K
            counts = apportion(shares(s,:),n);
            if cfg.progressiveElectrification
                type = nestedJoint(previous,counts,stream,s);
            else
                type = repelem((1:4)',counts(:));
                type = type(randperm(stream,n));
                type = type(:);
            end
            hp(:,s) = type==2 | type==4;
            ev(:,s) = type==3 | type==4;
            assert(isequal(accumarray(type,1,[4 1])',counts), ...
                'Joint allocation count mismatch.');
            previous = type;
        end
    end
    if cfg.progressiveElectrification
        for s = 1:K
            for q = 1:K
                if cfg.distributionMode=="Independent"
                    if shares(s,1)<=shares(q,1)
                        assert(all(~hp(:,s) | hp(:,q)),'HP nesting failed.');
                    end
                    if shares(s,2)<=shares(q,2)
                        assert(all(~ev(:,s) | ev(:,q)),'EV nesting failed.');
                    end
                elseif q==s+1
                    assert(all(~hp(:,s) | hp(:,q)) && ...
                        all(~ev(:,s) | ev(:,q)),'Joint nesting failed.');
                end
            end
        end
    end
    Design(r).Seed = seed;
    Design(r).HouseIndex = h;
    Design(r).EVIndex = e;
    Design(r).HasHeatPump = hp;
    Design(r).HasEV = ev;
end

%% 6. Compact study output
metadata.Version = "V6";
metadata.Scope = "Paired single-family electrification scenarios";
metadata.IntervalMinutes = 15;
metadata.Sampling = "Distinct matched WPuQ houses; distinct potential CINES EVs";
metadata.EnergyScaling = false;
metadata.Warning = "Hypothetical neighbours; no contemporaneous weather matching";
metadata.EnergyBoundary = "Separate grid-connected household loads; before sharing";
metadata.JointRounding = "Largest remainder; ties in base, HP, EV, both order";
Study = struct('Time',Time,'Annual',annual,'Existing_kWh',existing, ...
    'Pool',Pool,'Design',Design,'Scenarios',Scenarios,'cfg',cfg, ...
    'metadata',metadata);
end

%% Local helper functions
function chosen = ownership(u,p,mode)
if mode=="Bernoulli"
    chosen = u<p;
else
    chosen = false(size(u));
    [~,order] = sort(u);
    chosen(order(1:round(p*numel(u)))) = true;
end
end

function counts = apportion(shares,n)
% Hamilton / largest remainder rounding; exact total n.
quota = n*shares;
counts = floor(quota);
[~,order] = sortrows([-(quota-counts)' (1:4)'],[1 2]);
remaining = n-sum(counts);
counts(order(1:remaining)) = counts(order(1:remaining))+1;
assert(sum(counts)==n,'Invalid joint rounding.');
end

function type = nestedJoint(previous,target,stream,scenarioID)
% Find a feasible monotone transition between integer category counts.
% Existing HP/EV owners can only keep their technology or add the other.
old = accumarray(previous,1,[4 1])';
options = zeros(0,5);
for x = 0:old(2) % HP-only -> both
    for y = 0:old(3) % EV-only -> both
        addHP = target(2)-old(2)+x;
        addEV = target(3)-old(3)+y;
        addBoth = target(4)-old(4)-x-y;
        if min([addHP addEV addBoth])>=0 && ...
                target(1)+addHP+addEV+addBoth==old(1)
            options(end+1,:) = [x y addHP addEV addBoth]; %#ok<AGROW>
        end
    end
end
assert(~isempty(options), ...
    ['Joint scenario %d is incompatible with progressive electrification ' ...
     'after integer rounding. Change shares/order or disable progression.'], ...
    scenarioID);
q = options(randi(stream,size(options,1)),:);
type = previous;
a = shuffled(find(previous==2),stream);
b = shuffled(find(previous==3),stream);
c = shuffled(find(previous==1),stream);
type(a(1:q(1))) = 4;
type(b(1:q(2))) = 4;
type(c(1:q(3))) = 2;
type(c(q(3)+(1:q(4)))) = 3;
type(c(q(3)+q(4)+(1:q(5)))) = 4;
end

function v = shuffled(v,stream)
if ~isempty(v), v = v(randperm(stream,numel(v))); end
end

function S = readStage(file,fields)
assert(isfile(file),'Missing upstream stage: %s',char(file));
S = load(file,fields{:});
assert(all(isfield(S,fields)),'Incomplete upstream stage: %s',char(file));
end

function checkCatalog(S)
ids = strings(numel(S.Profiles),1);
for k = 1:numel(S.Profiles)
    ids(k) = string(S.Profiles(k).Metadata.ProfileID);
end
assert(isequal(ids,string(S.Catalog.ProfileID(:))), ...
    'Catalog and profile order mismatch. Rebuild the library.');
assert(numel(unique(ids))==numel(ids),'Duplicate profile IDs.');
end

function [E,original] = mapProfile(p,C,annual)
id = string(p.Metadata.ProfileID);
audit = C.ProfileAudit(C.ProfileAudit.ProfileID==id,:);
assert(height(audit)==1,'Missing or ambiguous calendar audit: %s',id);
map = C.Maps(audit.MapID);
assert(isequal(map.SourceTime(:),p.Time(:)), ...
    'Source grid changed for %s. Rerun calendar validation.',id);
idx = map.SourceIndex(:);
raw = p.Energy_kWh(:);
assert(numel(idx)==numel(C.Time) && all(idx>=1 & idx<=numel(raw)), ...
    'Invalid calendar indices: %s',id);
assert(all(isfinite(raw) & raw>=0),'Invalid source energy: %s',id);
original = sum(raw);
E = raw(idx);
assert(abs(original-audit.SourceAnnual_kWh)<1e-6 && ...
    abs(sum(E(annual))-audit.MappedAnnual_kWh)<1e-6, ...
    'Calendar energy audit differs for %s. Rerun validation.',id);
end
