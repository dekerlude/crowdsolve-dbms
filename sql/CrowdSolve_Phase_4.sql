-- CrowdSolve Phase 4: run after Phase 3 schema and seed.
USE crowdsolve;
SET time_zone = '+05:30';

DROP PROCEDURE IF EXISTS cs_pending_issues;
DROP PROCEDURE IF EXISTS cs_unread_report;
DROP PROCEDURE IF EXISTS cs_create_poll;
DROP PROCEDURE IF EXISTS cs_event_interest;
DROP FUNCTION IF EXISTS cs_issue_upvotes;
DROP FUNCTION IF EXISTS cs_vote_percentage;
DROP TRIGGER IF EXISTS cs_validate_vote;
DROP TRIGGER IF EXISTS cs_issue_notification;
DELIMITER //
CREATE PROCEDURE cs_pending_issues()
BEGIN
    DECLARE done BOOLEAN DEFAULT FALSE;
    DECLARE v_id BIGINT;
    DECLARE v_title VARCHAR(200);
    DECLARE v_status VARCHAR(11);
    DECLARE v_report JSON DEFAULT NULL;
    DECLARE cur CURSOR FOR
        SELECT issue_id, title, status FROM issue
        WHERE status <> 'Resolved' ORDER BY issue_id;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = TRUE;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION RESIGNAL;
    SET v_report = JSON_ARRAY();
    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_id, v_title, v_status;
        IF done THEN LEAVE read_loop; END IF;
        SET v_report = JSON_ARRAY_APPEND(v_report, '$',
            JSON_OBJECT('id', v_id, 'title', v_title,
                        'status', v_status));
    END LOOP;
    CLOSE cur;
    SELECT v_report AS pending_issues;
END//

CREATE PROCEDURE cs_unread_report()
BEGIN
    DECLARE done BOOLEAN DEFAULT FALSE;
    DECLARE v_id BIGINT;
    DECLARE v_name VARCHAR(120);
    DECLARE v_count BIGINT;
    DECLARE v_report JSON DEFAULT NULL;
    DECLARE cur CURSOR FOR
        SELECT resident_id, name FROM resident ORDER BY resident_id;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = TRUE;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION RESIGNAL;
    SET v_report = JSON_ARRAY();
    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_id, v_name;
        IF done THEN LEAVE read_loop; END IF;
        SELECT COUNT(*) INTO v_count FROM notification
        WHERE resident_id = v_id AND read_status = 'Unread';
        SET v_report = JSON_ARRAY_APPEND(v_report, '$',
            JSON_OBJECT('resident', v_name, 'unread', v_count));
    END LOOP;
    CLOSE cur;
    SELECT v_report AS unread_report;
END//

CREATE PROCEDURE cs_create_poll(
    IN p_question TEXT, IN p_first VARCHAR(300),
    IN p_second VARCHAR(300), OUT p_id BIGINT)
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SET p_id = NULL;
        RESIGNAL;
    END;
    SET p_id = NULL;
    START TRANSACTION;
    IF p_question IS NULL OR TRIM(p_question) = ''
       OR p_first IS NULL OR TRIM(p_first) = ''
       OR p_second IS NULL OR TRIM(p_second) = ''
       OR LOWER(TRIM(p_first)) = LOWER(TRIM(p_second)) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Provide question and distinct options';
    END IF;
    INSERT INTO poll(question) VALUES (TRIM(p_question));
    SET p_id = LAST_INSERT_ID();
    INSERT INTO poll_option(poll_id, option_no, option_text)
    VALUES (p_id, 1, TRIM(p_first)), (p_id, 2, TRIM(p_second));
    COMMIT;
END//

CREATE PROCEDURE cs_event_interest(
    IN p_resident BIGINT, IN p_event BIGINT,
    IN p_status VARCHAR(10), OUT p_id BIGINT)
BEGIN
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        SET p_id = NULL;
        RESIGNAL;
    END;
    SET p_id = NULL;
    IF p_status IS NULL OR p_status NOT IN
        ('Interested', 'Withdrawn') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid interest status';
    END IF;
    INSERT INTO event_interest(resident_id, event_id, interest_status)
    VALUES (p_resident, p_event, p_status)
    ON DUPLICATE KEY UPDATE
        event_interest_id = LAST_INSERT_ID(event_interest_id),
        interest_status = p_status, interest_date = CURRENT_TIMESTAMP;
    SET p_id = LAST_INSERT_ID();
END//

CREATE FUNCTION cs_issue_upvotes(p_issue BIGINT)
RETURNS BIGINT READS SQL DATA NOT DETERMINISTIC
BEGIN
    DECLARE v_count BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION RESIGNAL;
    IF NOT EXISTS (SELECT 1 FROM issue WHERE issue_id = p_issue) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Unknown issue';
    END IF;
    SELECT COUNT(*) INTO v_count FROM issue_upvote
    WHERE issue_id = p_issue;
    RETURN v_count;
END//

CREATE FUNCTION cs_vote_percentage(
    p_poll BIGINT, p_no SMALLINT UNSIGNED)
RETURNS DECIMAL(5,2) READS SQL DATA NOT DETERMINISTIC
BEGIN
    DECLARE v_total BIGINT;
    DECLARE v_count BIGINT;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION RESIGNAL;
    IF NOT EXISTS (SELECT 1 FROM poll_option
        WHERE poll_id = p_poll AND option_no = p_no) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Unknown option';
    END IF;
    SELECT COUNT(*), COUNT(CASE WHEN option_no = p_no THEN 1 END)
    INTO v_total, v_count FROM poll_vote WHERE poll_id = p_poll;
    IF v_total = 0 THEN RETURN 0.00; END IF;
    RETURN ROUND(100.0 * v_count / v_total, 2);
END//

CREATE TRIGGER cs_validate_vote BEFORE INSERT ON poll_vote
FOR EACH ROW
BEGIN
    DECLARE v_status VARCHAR(6) DEFAULT NULL;
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_status = NULL;
    SELECT status INTO v_status FROM poll
        WHERE poll_id = NEW.poll_id FOR UPDATE;
    IF v_status IS NULL OR v_status <> 'Open' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Poll missing or closed';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM poll_option
        WHERE poll_id = NEW.poll_id AND option_no = NEW.option_no) THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid poll option';
    END IF;
END//

CREATE TRIGGER cs_issue_notification AFTER UPDATE ON issue
FOR EACH ROW
BEGIN
    IF NEW.status NOT IN ('Reported', 'In Progress', 'Resolved') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Invalid issue status';
    END IF;
    IF OLD.status <> NEW.status THEN
        INSERT INTO notification(resident_id, announcement_id,
            type, title, message, read_status)
        VALUES (NEW.reported_by, NULL, 'Issue', 'Issue status updated',
            CONCAT('Issue ', NEW.issue_id, ': ', OLD.status,
                   ' -> ', NEW.status), 'Unread');
    END IF;
END//

DELIMITER ;

-- Demonstrations: run once on a fresh Phase 3 seed.
-- The poll creation demo commits a new poll; other write demos roll back.

-- cs_pending_issues
CALL cs_pending_issues();

-- cs_unread_report
CALL cs_unread_report();

-- cs_create_poll
CALL cs_create_poll('Preferred meeting day?', 'Saturday', 'Sunday', @pid);
SELECT @pid AS poll_id;
SELECT option_no, option_text FROM poll_option WHERE poll_id = @pid;

-- cs_event_interest
START TRANSACTION;
CALL cs_event_interest(2, 1, 'Interested', @eid);
SELECT @eid AS interest_id;
SELECT interest_status FROM event_interest WHERE event_interest_id = @eid;
ROLLBACK;

-- cs_issue_upvotes
SELECT cs_issue_upvotes(1) AS upvotes;

-- cs_vote_percentage
SELECT cs_vote_percentage(1, 1) AS percentage;

-- cs_validate_vote
START TRANSACTION;
INSERT INTO poll_vote(resident_id,poll_id,option_no) VALUES (3,1,1);
SELECT resident_id,poll_id,option_no FROM poll_vote WHERE resident_id=3;
ROLLBACK;


-- cs_issue_notification
START TRANSACTION;
UPDATE issue SET status='In Progress' WHERE issue_id=1;
SELECT resident_id,title,message,read_status FROM notification
WHERE title='Issue status updated' ORDER BY notification_id DESC LIMIT 1;
ROLLBACK;

-- Negative tests: uncomment and run individually; errors are expected.
-- INSERT INTO poll_vote(resident_id,poll_id,option_no) VALUES (3,1,99);
-- SELECT cs_issue_upvotes(-1);
-- CALL cs_create_poll('Test','Same','same',@bad);
-- CALL cs_event_interest(1,1,'Invalid',@bad);
-- SELECT cs_vote_percentage(1,99);