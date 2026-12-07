function [Members,Neighbour15,Community15,Summary,Monthly] = ...
    Community_load_model(Study,realizationID,scenarioID,memberCount)
% Quarter-hour demand for one simulated community
% Purpose      Combine household demand, heat-pump demand and residential EV charging for
%              the assigned members.
% Thesis       Modelling and Sizing of Community Battery Storage for
%              Peer-to-Peer Energy Sharing (Bachelor's thesis)
% Author       Andreas Schriefl, University of Klagenfurt
% Development  December 2026 (V6)
%
% Run          Call Community_load_model(Study,r,s) for the demand report or pass a fourth
%              argument for the first n members of the saved draw.
% Input        Study from Community_load_design.m and indices of the realisation and
%              electrification scenario.
% Output       Member assignments, quarter-hour loads by household and for the community,
%              and annual and monthly summaries.
% Conventions  Demand is nonnegative kWh per quarter-hour. Neighbour15 excludes the
%              producer. Community15 includes the producer household once. Monthly
%              summaries follow Austrian local time.
% Quality      Check unique members, ownership flags and energy conservation from the
%              individual profiles to the annual total.
% AI support   AI tools assisted with restructuring, documentation and verification.

%% 1. Resolve realization and scenario
validateattributes(realizationID,{'numeric'}, ...
    {'scalar','integer','>=',1,'<=',numel(Study.Design)});
validateattributes(scenarioID,{'numeric'}, ...
    {'scalar','integer','>=',1,'<=',height(Study.Scenarios)});
cfg = Study.cfg;
Time = Study.Time;
annual = Study.Annual;
existing = Study.Existing_kWh;
D = Study.Design(realizationID);
P = Study.Pool;
HC = P.Households; PC = P.HeatPumps; EC = P.EVs;
if nargin < 4
    memberCount = numel(D.HouseIndex);
    if isfield(cfg,'reportNeighbours'), memberCount = cfg.reportNeighbours; end
end
validateattributes(memberCount,{'numeric'},{'integer','scalar','positive','<=',numel(D.HouseIndex)});
members = (1:memberCount)';
houseIndex = D.HouseIndex(members);
hpIndex = houseIndex;
evIndex = D.EVIndex(members);
hasHP = D.HasHeatPump(members,scenarioID);
hasEV = D.HasEV(members,scenarioID);
n = numel(houseIndex);

%% 2. Activate selected technologies
base_kWh = P.Household_kWh(:,houseIndex);
hp_kWh = P.HeatPump_kWh(:,hpIndex).*double(hasHP');
ev_kWh = P.EV_kWh(:,evIndex).*double(hasEV');
HouseholdProfileID = HC.ProfileID(houseIndex);
PotentialHeatPumpProfileID = PC.ProfileID(hpIndex);
PotentialEVProfileID = EC.ProfileID(evIndex);
HeatPumpProfileID = PotentialHeatPumpProfileID;
HeatPumpProfileID(~hasHP) = "";
ElectricVehicleProfileID = PotentialEVProfileID;
ElectricVehicleProfileID(~hasEV) = "";
EVOriginalHouseholdProfileID = EC.MatchedHouseholdProfileID(evIndex);
EVOriginalHouseholdProfileID(~hasEV) = "";
EVHouseholdType = EC.HouseholdType(evIndex);
EVHouseholdType(~hasEV) = "";
sourceAnnual = [P.SourceHousehold_kWh(houseIndex), ...
    P.SourceHeatPump_kWh(hpIndex).*double(hasHP), ...
    P.SourceEV_kWh(evIndex).*double(hasEV)];
mappedAnnual = [sum(base_kWh(annual,:),1)', ...
    sum(hp_kWh(annual,:),1)',sum(ev_kWh(annual,:),1)'];
load_kWh = base_kWh+hp_kWh+ev_kWh;

%% 3. Member-level and aggregate results
% All energies are kWh per quarter-hour. Positive values are demand.
% Keep separate member columns for subsequent P2P allocation.
MemberID = compose("H%02d",(1:n)');
PhysicalHouseholdID = HC.PhysicalHouseholdID(houseIndex);
SourceYear = HC.SourceYear(houseIndex);
LivingArea_m2 = HC.LivingArea_m2(houseIndex);
NumberOfInhabitants = HC.NumberOfInhabitants(houseIndex);
Members = table(MemberID,PhysicalHouseholdID,HouseholdProfileID, ...
    SourceYear,LivingArea_m2,NumberOfInhabitants,hasHP,hasEV, ...
    HeatPumpProfileID,ElectricVehicleProfileID, ...
    EVOriginalHouseholdProfileID,EVHouseholdType, ...
    'VariableNames',{'MemberID','PhysicalHouseholdID','HouseholdProfileID', ...
    'SourceYear','LivingArea_m2','NumberOfInhabitants','HasHeatPump', ...
    'HasEV','HeatPumpProfileID','ElectricVehicleProfileID', ...
    'EVOriginalHouseholdProfileID','EVHouseholdType'});
Members.PotentialHeatPumpProfileID = PotentialHeatPumpProfileID;
Members.PotentialEVProfileID = PotentialEVProfileID;
Members.SourceHousehold_kWh = sourceAnnual(:,1);
Members.SourceHeatPump_kWh = sourceAnnual(:,2);
Members.SourceEV_kWh = sourceAnnual(:,3);
Members.AnnualHousehold_kWh = mappedAnnual(:,1);
Members.AnnualHeatPump_kWh = mappedAnnual(:,2);
Members.AnnualEV_kWh = mappedAnnual(:,3);
Members.AnnualLoad_kWh = sum(mappedAnnual,2);
Members.AnnualMappingDifference_kWh = sum(mappedAnnual-sourceAnnual,2);
Members.AnnualPeak_kW = max(load_kWh(annual,:),[],1)'*4;
Neighbour15 = struct('Time',Time,'MemberID',MemberID, ...
    'household_kWh',base_kWh,'heat_pump_kWh',hp_kWh, ...
    'ev_kWh',ev_kWh,'load_kWh',load_kWh);
Community15 = table(Time,existing,sum(base_kWh,2),sum(hp_kWh,2), ...
    sum(ev_kWh,2),sum(load_kWh,2),existing+sum(load_kWh,2), ...
    'VariableNames',{'Time','existing_household_kWh', ...
    'neighbour_household_kWh','neighbour_heat_pump_kWh', ...
    'neighbour_ev_kWh','neighbour_load_kWh','community_load_kWh'});

%% 4. Consistency checks
assert(numel(unique(PhysicalHouseholdID))==n,'Duplicate household.');
assert(numel(unique(hpIndex(hasHP)))==nnz(hasHP),'Duplicate HP.');
assert(numel(unique(evIndex(hasEV)))==nnz(hasEV),'Duplicate EV.');
assert(all(isfinite(load_kWh(:)) & load_kWh(:)>=0), ...
    'Invalid member load.');
assert(~any(any(hp_kWh(:,~hasHP))) && ~any(any(ev_kWh(:,~hasEV))), ...
    'Inactive technology has nonzero consumption.');
residual = Community15.neighbour_load_kWh - ...
    Community15.neighbour_household_kWh - ...
    Community15.neighbour_heat_pump_kWh - Community15.neighbour_ev_kWh;
assert(max(abs(residual))<1e-9,'Neighbour energy balance failed.');
assert(abs(sum(Members.AnnualLoad_kWh)- ...
    sum(Community15.neighbour_load_kWh(annual)))<1e-6, ...
    'Annual member energy balance failed.');

% The storage stage requests member demands only.
if nargout<=3, return; end

%% 5. Annual and monthly evaluation
A = Community15(annual,:);
Summary = table(n,nnz(hasHP),nnz(hasEV),cfg.sourceYear, ...
    sum(A.existing_household_kWh),sum(A.neighbour_household_kWh), ...
    sum(A.neighbour_heat_pump_kWh),sum(A.neighbour_ev_kWh), ...
    sum(A.neighbour_load_kWh),sum(A.community_load_kWh), ...
    4*max(A.neighbour_load_kWh),4*max(A.community_load_kWh), ...
    sum(Members.AnnualMappingDifference_kWh),max(abs(residual)), ...
    'VariableNames',{'Neighbours','HeatPumps','EVs','WPuQSourceYear', ...
    'ExistingHousehold_kWh','NeighbourHousehold_kWh', ...
    'NeighbourHeatPump_kWh','NeighbourEV_kWh','NeighbourLoad_kWh', ...
    'CommunityLoad_kWh','NeighbourPeak_kW','CommunityPeak_kW', ...
    'MappingDifference_kWh','MaxBalanceError_kWh'});
local = A.Time; local.TimeZone = cfg.localTimeZone;
monthNumber = month(local);
firstMonth = month(local(1));
monthOrder = mod((firstMonth-1)+(0:11),12)+1;
monthlyValues = zeros(12,5);
for k = 1:12
    use = monthNumber==monthOrder(k);
    monthlyValues(k,:) = sum(A{use,2:6},1);
end
Monthly = array2table(monthlyValues,'VariableNames', ...
    {'ExistingHousehold_kWh','NeighbourHousehold_kWh', ...
    'NeighbourHeatPump_kWh','NeighbourEV_kWh','NeighbourLoad_kWh'});
Monthly = addvars(Monthly,monthOrder(:),'Before',1, ...
    'NewVariableNames','Month');
Monthly.CommunityLoad_kWh = Monthly.ExistingHousehold_kWh + ...
    Monthly.NeighbourLoad_kWh;

%% 6. Scenario descriptors
Summary = addvars(Summary,realizationID,D.Seed, ...
    Study.Scenarios.Scenario(scenarioID),'Before',1, ...
    'NewVariableNames',{'Realization','Seed','Scenario'});
Summary.BaseOnly = nnz(~hasHP & ~hasEV);
Summary.HeatPumpOnly = nnz(hasHP & ~hasEV);
Summary.EVOnly = nnz(~hasHP & hasEV);
Summary.Both = nnz(hasHP & hasEV);
Summary.RealizedHeatPumpShare = nnz(hasHP)/n;
Summary.RealizedEVShare = nnz(hasEV)/n;
if cfg.distributionMode=="Independent"
    Summary.RequestedHeatPumpShare = Study.Scenarios.HeatPumpShare(scenarioID);
    Summary.RequestedEVShare = Study.Scenarios.EVShare(scenarioID);
else
    s = Study.Scenarios(scenarioID,:);
    Summary.RequestedHeatPumpShare = s.HeatPumpOnlyShare+s.BothShare;
    Summary.RequestedEVShare = s.EVOnlyShare+s.BothShare;
end
end
