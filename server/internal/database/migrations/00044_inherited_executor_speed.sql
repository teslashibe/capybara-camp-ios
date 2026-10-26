-- +goose Up
-- An empty executor speed keeps the executor session's own tier.
ALTER TABLE planning_execution_approvals DROP CONSTRAINT planning_execution_approvals_speed_check;
ALTER TABLE planning_execution_approvals ADD CONSTRAINT planning_execution_approvals_speed_check CHECK(speed IN ('','standard','fast','ultrafast'));

-- +goose Down
UPDATE planning_execution_approvals SET speed='standard' WHERE speed='';
ALTER TABLE planning_execution_approvals DROP CONSTRAINT planning_execution_approvals_speed_check;
ALTER TABLE planning_execution_approvals ADD CONSTRAINT planning_execution_approvals_speed_check CHECK(speed IN ('standard','fast','ultrafast'));
